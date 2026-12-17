import CoreVideo
import Foundation

// Immutable geometry for one visually verified scrolling area. Learn each
// edge independently because blank page margins can hide the text bounds.
struct ScrollBox: Equatable {
  let x:Int, y:Int, w:Int, h:Int
  var column=false
  var rect:CGRect { CGRect(x:x,y:y,width:w,height:h) }

  struct Evidence {
    private var edges=[CGRect]()
    private var strong=[CGRect]()
    private var columns=[CGRect]()
    private var traveled=[Int]()
    // Measure occlusion in screen coordinates. The same line of text
    // travels with the document, but a translucent header stays put.
    private var ceilings=[Int](),floors=[Int]()
    mutating func boundary(_ check:ScrollRows.Comparison,in box:ScrollBox,
                           moving m:ScrollField.Match) {
      guard box.column,m.shift != 0,m.shift%2==0,m.support>=28,
            m.support>m.second*3,m.matches>=512,m.error<2.65,
            m.missed*10<m.matches,check.interior>=2048,
            check.innerBad*100<check.interior,check.innerWorst<=max(6,box.w/44)
            else{return}
      if check.topPeak>max(6,box.w/44) {
        ceilings.append(box.y+check.topEnd)
        if ceilings.count>6 {ceilings.removeFirst()}
      }
      if check.bottomPeak>max(6,box.w/44) {
        floors.append(box.y+box.h-check.bottomEnd)
        if floors.count>6 {floors.removeFirst()}
      }
    }
    private func boundaryVote(_ points:[Int],from:Int,sign:Int,limit:Int)->Int {
      // Repeated failures near one edge may change the *next* bank.
      // A disagreement in the interior may never be hidden by a crop.
      let cuts=points.map{($0-from)*sign}.filter{$0>0 && $0<=limit}.sorted()
      guard cuts.count>=2 else{return 0}
      let mid=cuts[cuts.count/2]
      let supported=cuts.filter{abs($0-mid)<=24}
      guard supported.count>=2,supported.count*2>=cuts.count,let end=supported.last else{return 0}
      return min(limit,(end+7) & ~1)
    }
    // The first and last line of a message are content, not viewport
    // boundaries. Follow an anchored text column across several paragraphs.
    // This only proposes a region. No cached rows can be displayed before
    // the normal Y/UV and optical-to-input checks have passed.
    private mutating func column(_ m:ScrollField.Match,width:Int,height:Int,focus:CGPoint)->ScrollBox? {
      let q=m.box
      guard m.shift%2==0,abs(m.shift)>=2,m.support>=28,m.support>m.second*3,
            m.matches>=512,m.error<2.65,m.missed*10<m.matches,m.fixed<0.14,
            q.width>=256,q.height>=288,abs(m.shift)*3<Int(q.height) else{return nil}
      let pt=CGPoint(x:focus.x*CGFloat(width),y:focus.y*CGFloat(height))
      guard q.insetBy(dx:10,dy:12).contains(pt) else{return nil}
      if let previous=columns.last {
        let shared=q.intersection(previous)
        if shared.isNull || shared.width<min(previous.width,q.width)*0.8 ||
           shared.height<min(previous.height,q.height)*0.65 {
          columns.removeAll(keepingCapacity:true);traveled.removeAll(keepingCapacity:true)
          ceilings.removeAll(keepingCapacity:true);floors.removeAll(keepingCapacity:true)
        }
      }
      columns.append(q);traveled.append(m.shift)
      if columns.count>32 {columns.removeFirst();traveled.removeFirst()}
      let n=columns.count
      guard n>=10,abs(traveled.reduce(0,+))>=max(100,Int(q.height/7)) else{return nil}
      func bounds(_ side:KeyPath<CGRect,CGFloat>)->(Int,Int,Int) {
        let a=columns.map {Int($0[keyPath:side])}.sorted()
        return (a[n/6],a[n/2],a[n-1-n/6])
      }
      let l=bounds(\.minX),r=bounds(\.maxX),u=bounds(\.minY),d=bounds(\.maxY)
      let ww=r.1-l.1,hh=d.1-u.1
      let left=l.2-l.0<=8,right=r.2-r.0<=8
      guard left || right,ww>=240,hh>=240,
            max(r.2-r.0,l.2-l.0)<=ww/4,
            max(u.2-u.0,d.2-d.0)<hh/3 else{return nil}
      // With one aligned edge the opposite side can be ragged. Include
      // the observed ends of longer lines, bounded by the stable votes.
      let outerLeft=max(l.0-ww/8,columns.map{Int($0.minX)}.min() ?? l.0)
      let outerRight=min(r.2+ww/8,columns.map{Int($0.maxX)}.max() ?? r.2)
      let x=max(0,left ? l.1:outerLeft) & ~1
      let start=(max(0,u.0)+1) & ~1,end=min(height,d.2) & ~1
      let limit=min(160,(end-start)/8) & ~1
      let y=start+boundaryVote(ceilings,from:start,sign:1,limit:limit)
      let bottom=end-boundaryVote(floors,from:end,sign:-1,limit:limit)
      let w=(min(width,(right ? r.1:outerRight)+1)-x) & ~1,h=bottom-y
      guard w>=240,h>=240,w*h<=5_242_880 else{return nil}
      let box=ScrollBox(x:x,y:y,w:w,h:h,column:true)
      guard box.rect.insetBy(dx:12,dy:12).contains(pt) else{return nil}
      return box
    }
    mutating func add(_ m:ScrollField.Match,width:Int,height:Int,focus:CGPoint)->ScrollBox? {
      let flexible=column(m,width:width,height:height,focus:focus)
      guard m.precise,m.shift%2==0,abs(m.shift)>=4,
            m.matches>=120,m.missed*14<=m.matches,m.fixed<0.021,m.error<=3.5 else {return flexible}
      if edges.count>=30 {edges.removeFirst()}
      edges.append(m.box)
      // A paragraph, image and sticky section may have quite different
      // visible spans. A run of four intrinsically well defined rectangles
      // can agree on *all four* edges before the older votes have expired.
      let q=m.box
      if m.matches>=384,m.missed*45<=m.matches,m.fixed<0.012,m.error<2.0,
         m.support>=24,m.support>m.second*3 {
        strong.append(q)
        if strong.count>7 {strong.removeFirst()}
      } else {strong.removeAll(keepingCapacity:true)}
      let recent=strong.filter { abs($0.minX-q.minX)<=4 && abs($0.minY-q.minY)<=3 &&
        abs($0.maxX-q.maxX)<=4 && abs($0.maxY-q.maxY)<=3 }
      let fast=recent.count>=4 && recent.count*3>=strong.count*2
      let votes=fast ? recent:edges
      guard fast || votes.count>=9 else{return flexible}
      // Anchor to the best-supported cluster, rejecting unstable edges.
      func edge(_ samples:[Int],_ radius:Int)->Int? {
        let a=samples.sorted()
        var i=0,best=0,k=0
        for j in a.indices {
          while a[j]-a[i]>radius {i+=1}
          if j-i+1>best {best=j-i+1;k=i}
        }
        guard best*2>=a.count,best >= (fast ? 4:5) else{return nil}
        return a[k+best/2]
      }
      guard let l=edge(votes.map{Int($0.minX)},6),
            let r=edge(votes.map{Int($0.maxX)},10),
            let t=edge(votes.map{Int($0.minY)},6),
            let b=edge(votes.map{Int($0.maxY)},8) else{return flexible}
      let x=(l+1) & ~1,y=(t+1) & ~1,w=(min(width,r)-x) & ~1,h=(min(height,b)-y) & ~1
      guard x>=0,y>=0,w>=240,h>=176,x+w<=width,y+h<=height,
            w*h<=5_242_880 else{return nil}
      let box=ScrollBox(x:x,y:y,w:w,h:h)
      let p=CGPoint(x:focus.x*CGFloat(width),y:focus.y*CGFloat(height))
      guard box.rect.insetBy(dx:12,dy:12).contains(p) else{return nil}
      return box
    }
  }
}

// One continuous interval of document coordinates. The storage is a
// circular buffer, never an unbounded collection of decoder surfaces.
// Only actual decoded pixels can extend the interval. Projections do not
// feed the detector, the HEVC reference chain or the acknowledgement path.
final class ScrollRows {
  let box:ScrollBox
  private let storage:UnsafeMutablePointer<UInt8>
  private let count:Int,capacity:Int
  private let pool:CVPixelBufferPool
  private let format:OSType
  private let width:Int,height:Int
  private(set) var origin=0,lower=0,upper=0
  private(set) var mismatch=0.0
  private(set) var compared=0
  struct Comparison {
    var worst=0,line=0,luma=0,chroma=0,n=0
    var topPeak=0,bottomPeak=0,topEnd=0,bottomEnd=0
    var innerBad=0,interior=0,innerWorst=0
    var onEdges=0,bands=0
    var trimmed=false,detailUpdate=false
  }
  private(set) var comparison=Comparison()
  // A short repaint on the returning edge must not invalidate the
  // opposite side or prove the following rows. Keep them out of the
  // projection interval until fresh, independently checked strips agree.
  private struct Boundary {
    var cut:Int,streak=0,rows=0,detail=0
  }
  private var low:Boundary?,high:Boundary?
  private(set) var reopened=0,blocked=0
  var usableLower:Int {max(lower,low?.cut ?? lower)}
  var usableUpper:Int {min(upper,high?.cut ?? upper)}
  private func inspect(_ start:Int,_ end:Int,top:Int,direction:Int,changed:Bool,strict:Bool,
                       y:UnsafePointer<UInt8>,uv:UnsafePointer<UInt8>,ys:Int,cs:Int) {
    guard start<end,direction != 0 else{return}
    let backward=direction>0,edge=backward ? top : top+box.h
    var gate=backward ? low:high
    let previous=gate?.cut ?? (backward ? origin:origin+box.h)
    guard changed || (gate != nil && (backward ? edge<previous : edge>previous)) else{return}
    // Inspect the disputed strip more densely than the initial 6x10
    // vote. A four-row strip can otherwise be discarded for one sample.
    var bad=0,total=0,texture=0,peak=0,uvErrors=0
    let from=changed || backward ? start:max(start,previous)
    let until=changed || !backward ? end:min(end,previous)
    if from<until {
      for sy in stride(from:from,to:until,by:2) {
        let yp=y+(sy-top)*ys,cp=uv+(sy-top)/2*cs
        let old=row(sy,false),oc=row(sy,true)
        var line=0
        for x in stride(from:2+(sy & 2),to:box.w-1,by:4) {
          let chroma=abs(Int(cp[x])-Int(oc[x]))>24 || abs(Int(cp[x+1])-Int(oc[x+1]))>24
          let delta=abs(Int(yp[x])-Int(old[x]))
          if chroma {uvErrors+=1}
          if delta>29 || chroma {bad+=1;line+=1}
          else if delta<=10 && abs(Int(yp[x])-Int(yp[x-2]))>24 {texture+=1}
          total+=1
        }
        peak=max(peak,line)
      }
    }
    let agrees = total>=100 && bad*200<=total && uvErrors*500<=total &&
      peak<=max(2,box.w/140)
    if changed && gate==nil {
      comparison.trimmed=true
      if strict && agrees {return}
    }
    if !agrees || !strict {
      if gate==nil {blocked+=1}
      gate=Boundary(cut:edge)
      comparison.trimmed=true
    } else if var g=gate {
      g.cut=edge
      g.streak+=1
      g.rows+=until-from
      g.detail+=texture
      if g.streak>=2,g.rows>=20,g.detail>=24 {
        reopened+=1;gate=nil
      } else {gate=g}
    }
    if backward {low=gate} else {high=gate}
  }

  init?(_ box:ScrollBox,frame:CVPixelBuffer) {
    let f=CVPixelBufferGetPixelFormatType(frame)
    guard f==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
          f==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
          box.w>=240,box.h>=176,box.x>=0,box.y>=0,
          (box.w|box.h|box.x|box.y)&1==0,
          box.x+box.w<=CVPixelBufferGetWidth(frame),
          box.y+box.h<=CVPixelBufferGetHeight(frame) else{return nil}
    // Up to 20 MiB of Y and UV for one active, short-lived viewport.
    let rows=min(8192,(20*1024*1024*2/(3*box.w)) & ~1)
    guard rows>=box.h+128 else{return nil}
    let attrs:[CFString:Any]=[
      kCVPixelBufferPixelFormatTypeKey:f,kCVPixelBufferWidthKey:box.w,
      kCVPixelBufferHeightKey:box.h,kCVPixelBufferMetalCompatibilityKey:true,
      kCVPixelBufferIOSurfacePropertiesKey:[:]
    ]
    var p:CVPixelBufferPool?
    guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&p)==kCVReturnSuccess,let p else{return nil}
    self.box=box;format=f
    width=CVPixelBufferGetWidth(frame);height=CVPixelBufferGetHeight(frame)
    pool=p
    capacity=rows
    count=rows*box.w*3/2
    storage = .allocate(capacity:count)
    // No unobserved memory is ever indexed. An empty interval starts
    // exactly at the first real capture's top row.
    guard observe(frame,shift:0) else{return nil}
  }
  deinit {storage.deallocate()}
  @inline(__always) private func row(_ y:Int,_ chroma:Bool)->UnsafeMutablePointer<UInt8> {
    var i=y % capacity
    if i<0 {i+=capacity}
    return storage+(chroma ? capacity*box.w+(i/2)*box.w:i*box.w)
  }
  func contains(_ top:Int)->Bool {
    top>=usableLower && top<=usableUpper-box.h && top%2==0
  }
  // Validate motion on independent points including chroma and the newly
  // exposed edge. A single high-error block in the interior can be a
  // floating control or another window. In that case discard this history.
  func recover(_ frame:CVPixelBuffer,near estimate:Int)->Bool {
    guard estimate != 0,abs(estimate)*3<box.h*2 else{return false}
    for offset in [0,-2,2,-4,4] {
      let shift=(estimate & ~1)+offset
      if shift != 0,observe(frame,shift:shift,recovering:true) {return true}
    }
    return false
  }
  // A dormant set of rows is read-only until two independently decoded
  // positions have been identified. A proposed absolute address may be
  // far from the previous origin, but the entire viewport must be present.
  func recognizes(_ frame:CVPixelBuffer,at y:Int)->Bool {
    guard contains(y) else{return false}
    return observe(frame,shift:origin-y,recovering:true,verifyOnly:true)
  }
  // An input acknowledgement can lead the visible document by one or
  // several wheel events. It is a search hint only. Require a unique
  // match of existing vertical detail before the full two-plane check.
  func locate(_ frame:CVPixelBuffer,near estimate:Int)->Int? {
    if recognizes(frame,at:estimate) {return estimate}
    let radius=min(68,box.h/8)
    let start=max(usableLower,estimate-(radius & ~1))
    let stop=min(usableUpper-box.h,estimate+(radius & ~1))
    guard start<stop,estimate%2==0,CVPixelBufferGetWidth(frame)==width,
          CVPixelBufferGetHeight(frame)==height,CVPixelBufferGetPixelFormatType(frame)==format,
          CVPixelBufferGetPlaneCount(frame)==2,CVPixelBufferLockBaseAddress(frame,.readOnly)==kCVReturnSuccess
          else {return nil}
    let candidate:Int? = {
      defer {CVPixelBufferUnlockBaseAddress(frame,.readOnly)}
      guard let ptr=CVPixelBufferGetBaseAddressOfPlane(frame,0)?.assumingMemoryBound(to:UInt8.self) else{return nil}
      let pitch=CVPixelBufferGetBytesPerRowOfPlane(frame,0)
      guard pitch>=box.x+box.w else {return nil}
      var points=[(x:Int,y:Int,v:Int)]()
      points.reserveCapacity(192)
      var bands=0
      for y in stride(from:4,to:box.h-3,by:max(3,box.h/48)) {
        let p=ptr+(y+box.y)*pitch+box.x
        for x in stride(from:3+y%11,to:box.w-3,by:max(4,box.w/60)) {
          let v=Int(p[x])
          if abs(v-Int(p[x+pitch*2]))>=32 || abs(v-Int(p[x-pitch*2]))>=32 {
            points.append((x,y,v))
            bands |= 1 << (y*8/box.h)
          }
        }
      }
      guard points.count>=32,bands.nonzeroBitCount>=4 else{return nil}
      let strideBy=max(1,points.count/180)
      var winner=0,best=0,second=0
      for top in stride(from:start,through:stop,by:2) {
        var score=0
        for j in stride(from:0,to:points.count,by:strideBy) {
          let q=points[j],error=abs(q.v-Int(row(top+q.y,false)[q.x]))
          score+=error<12 ? 2 : (error>26 ? -2:0)
        }
        if score>best {second=best;best=score;winner=top}
        else {second=max(second,score)}
      }
      guard best*strideBy*2>=points.count*3,best-second>=max(10,best/8) else{return nil}
      return winner
    }()
    guard let candidate,recognizes(frame,at:candidate) else{return nil}
    return candidate
  }
  func relocate(_ frame:CVPixelBuffer,at y:Int)->Bool {
    guard contains(y) else{return false}
    let previous=origin
    origin=y
    if observe(frame,shift:0,recovering:true) {return true}
    origin=previous
    return false
  }
  func observe(_ frame:CVPixelBuffer,shift:Int,recovering:Bool=false,verifyOnly:Bool=false,
               calibrated:Bool=false)->Bool {
    if !verifyOnly {comparison=Comparison()}
    guard shift%2==0,verifyOnly ? contains(origin-shift) : abs(shift)*3<box.h*2,
          CVPixelBufferGetPixelFormatType(frame)==format,CVPixelBufferGetPlaneCount(frame)==2,
          CVPixelBufferGetWidth(frame)==width,CVPixelBufferGetHeight(frame)==height,
          CVPixelBufferLockBaseAddress(frame,.readOnly)==kCVReturnSuccess else{return false}
    defer {CVPixelBufferUnlockBaseAddress(frame,.readOnly)}
    let top=origin-shift, bottom=top+box.h
    let luma=CVPixelBufferGetBytesPerRowOfPlane(frame,0)
    let chroma=CVPixelBufferGetBytesPerRowOfPlane(frame,1)
    guard luma>=box.x+box.w,chroma>=box.x+box.w,
          CVPixelBufferGetHeightOfPlane(frame,1)>=(box.y+box.h)/2,
          let y=CVPixelBufferGetBaseAddressOfPlane(frame,0)?.assumingMemoryBound(to:UInt8.self),
          let uv=CVPixelBufferGetBaseAddressOfPlane(frame,1)?.assumingMemoryBound(to:UInt8.self)
          else{return false}
    let a=y+box.y*luma+box.x,b=uv+(box.y/2)*chroma+box.x
    let first=max(top,lower),last=min(bottom,upper)
    if upper>lower {
      guard last-first>=box.h/3 else{return false}
      var bad=0,n=0,worst=0,edges=0,details=Comparison()
      var revealed=0,revised=0,worstReveal=0
      var vertical=0,bands=0
      let near=max(origin,top),far=min(origin,top)+box.h
      let boundary=box.column && !recovering && !verifyOnly && shift != 0 ? min(160,box.h/8):0
      for sy in stride(from:first,to:last,by:6) {
        let l=a+(sy-top)*luma,c=b+((sy-top)/2)*chroma
        let ol=row(sy,false),oc=row(sy,true)
        let fresh = !verifyOnly && !recovering && (sy<origin || sy>=origin+box.h)
        var line=0
        let before=n
        for x in stride(from:abs(sy%8),to:box.w-1,by:10) {
          let k=x & ~1
          let dy=abs(Int(l[x])-Int(ol[x]))
          if recovering,x>=2,abs(Int(l[x])-Int(l[x-2]))>28 {edges+=1}
          if verifyOnly,sy-first>=2,last-sy>2,dy<=10,
             abs(Int(l[x])-Int(l[x-2*luma]))>28 || abs(Int(l[x])-Int(l[x+2*luma]))>28 {
            vertical+=1
            bands |= 1 << ((sy-first)*8/(last-first))
          }
          let dc=max(abs(Int(c[k])-Int(oc[k])),abs(Int(c[k+1])-Int(oc[k+1])))
          if fresh {
            if dy>29 || dc>24 {revised+=1;line+=1}
            revealed+=1
            continue
          }
          if dy>29 {
            details.luma+=1
            // A text refinement changes samples on an existing stroke.
            // Require local contrast in BOTH surfaces at the same point.
            // Do not treat flat new content as an antialiasing change.
            if calibrated,x>=1,sy>first,sy+1<last {
              let u=Int(l[x]),v=Int(ol[x])
              let h=max(abs(u-Int(l[x-1])),abs(u-Int(l[x+1])))
              let k=max(abs(v-Int(ol[x-1])),abs(v-Int(ol[x+1])))
              if (h>=22 || abs(u-Int(l[x-luma]))>=22 || abs(u-Int(l[x+luma]))>=22),
                 (k>=22 || abs(v-Int(row(sy-1,false)[x]))>=22 || abs(v-Int(row(sy+1,false)[x]))>=22) {
                details.onEdges+=1
                details.bands |= 1 << ((sy-first)*8/(last-first))
              }
            }
          }
          if dc>24 {details.chroma+=1}
          if dy>29 || dc>24 {bad+=1;line+=1}
          n+=1
        }
        if fresh {worstReveal=max(worstReveal,line);continue}
        if boundary>0 {
          // Compare distances in the shared part of the two viewports.
          // Exclude new strips and compensate for the actual shift.
          let fromTop=sy-near,fromBottom=far-sy
          if fromTop<boundary {
            details.topPeak=max(details.topPeak,line)
            if line>max(2,box.w/200) {details.topEnd=max(details.topEnd,fromTop+6)}
          } else if fromBottom<=boundary {
            details.bottomPeak=max(details.bottomPeak,line)
            if line>max(2,box.w/200) {details.bottomEnd=max(details.bottomEnd,fromBottom)}
          } else {
            details.innerBad+=line;details.interior+=n-before
            details.innerWorst=max(details.innerWorst,line)
          }
        }
        if sy-first>=6 && last-sy>6 && line>worst {worst=line;details.line=sy-top}
        if verifyOnly,bad>max(8,box.w*box.h/14000) {return false}
      }
      if verifyOnly {
        // Reject uniform fills, repeated horizontal lines and sparse
        // headers. Evidence of vertical detail must span the viewport.
        return n>=1024 && edges>=64 && vertical>=70 && bands.nonzeroBitCount>=4 &&
          bad*250<=n && worst<=max(5,box.w/70)
      }
      mismatch=Double(bad)/Double(max(n,1))
      compared=n
      details.n=n;details.worst=worst
      details.detailUpdate = calibrated && !recovering && n>=2048 && details.chroma==0 &&
        mismatch>=0.013 && mismatch<0.023 && details.bands.nonzeroBitCount>=3 &&
        details.onEdges*5>=bad*4 && worst<=box.w/44
      comparison=details
      guard n>=192,mismatch<0.013 || details.detailUpdate,worst<=max(6,box.w/44) else{return false}
      if recovering && (edges<64 || mismatch>0.0035) {return false}
      if !recovering,shift != 0 {
        let changed=revealed>0 && (revised*150>revealed || worstReveal>max(4,box.w/80))
        inspect(shift>0 ? first:max(first,origin+box.h),shift>0 ? min(last,origin):last,
                top:top,direction:shift,changed:changed,strict:mismatch<0.004 && n>=2048,
                y:a,uv:b,ys:luma,cs:chroma)
      }
    }
    guard !verifyOnly else{return false}
    // Copy real rows, including any newly arrived refinements to the
    // overlapping span. The preflight above runs before the first write.
    for i in 0..<box.h {
      memcpy(row(top+i,false),a+i*luma,box.w)
      if i%2==0 {memcpy(row(top+i,true),b+(i/2)*chroma,box.w)}
    }
    origin=top
    lower=min(lower,top);upper=max(upper,bottom)
    if upper-lower>capacity {
      if shift>0 {upper=lower+capacity} else {lower=upper-capacity}
    }
    if let l=low {
      if lower>=l.cut || top<=lower {low=nil}
      else if top<l.cut {low=Boundary(cut:top)}
    }
    if let r=high {
      if upper<=r.cut || bottom>=upper {high=nil}
      else if bottom>r.cut {high=Boundary(cut:bottom)}
    }
    return true
  }
  func copySection(at top:Int)->DesktopGPU.Section? {
    guard contains(top) else{return nil}
    var image:CVPixelBuffer?
    // The last good section and the next one can coexist with GPU work
    // for two drawables. Never wait for WindowServer to recycle an image.
    let throttle=[kCVPixelBufferPoolAllocationThresholdKey:6] as CFDictionary
    guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,throttle,&image)==kCVReturnSuccess,
          let image, CVPixelBufferLockBaseAddress(image,[])==kCVReturnSuccess else{return nil}
    defer {CVPixelBufferUnlockBaseAddress(image,[])}
    for plane in 0...1 {
      guard let dst=CVPixelBufferGetBaseAddressOfPlane(image,plane) else{return nil}
      let step=CVPixelBufferGetBytesPerRowOfPlane(image,plane)
      let delta=1<<plane
      guard step>=box.w,CVPixelBufferGetHeightOfPlane(image,plane)>=box.h/delta else{return nil}
      for i in 0..<(box.h/delta) {
        memcpy(dst+i*step,row(top+i*delta,plane==1),box.w)
      }
    }
    return DesktopGPU.Section(image:image,x:box.x,y:box.y)
  }
}
