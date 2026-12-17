import CoreVideo
import Foundation

struct RegionChoice {
  let bytes: Data
  let shift: PixelShift
  let literal: Int
  // Only very small changes may run without a simultaneous encode.
  var small: Bool { shift == .none && literal <= 32_768 && bytes.count <= 1_050 }

  static func make(_ frame:RegionFrame,quick:Bool,limit:Int) -> RegionChoice? {
    guard !quick || (frame.shift == .none && frame.pixels.count<=32_768) else {return nil}
    let bound=quick ? min(1050,limit):limit
    func pack(_ unit:RegionFrame,_ budget:Int)->Data? {
      if unit.pixels.count<4096,let low=unit.packed(.lz4,limit:min(budget,640)) {return low}
      return unit.packed(.lzfse,limit:budget)
    }
    var best:Data?
    if let sparse=frame.sparse(),sparse.pixels.count*4<=frame.pixels.count*3 {
      best=pack(sparse,bound)
    }
    // Compare encodings when it can save meaningful bytes. A short
    // sparse update already fitting a single packet needs no second pass.
    if let encoded=best {
      if encoded.count>1050,encoded.count*6>frame.pixels.count,
         let other=pack(frame,encoded.count-1) {best=other}
    } else {best=pack(frame,bound)}
    guard let data=best else {return nil}
    return RegionChoice(bytes:data,shift:frame.shift,literal:frame.pixels.count)
  }
}

struct RegionBudget {
  enum Mode {case video, compare, quick}
  private var good=0, discarded=0, skip=0, cost=0, run=0
  private(set) var count=0, saved=0, fast=0, translated=0
  mutating func restart() {
    good=0;discarded=0;skip=0;cost=0;run=0
  }
  mutating func mode(allowed:Bool,afterBase:Bool,confirmed:Bool) -> Mode {
    guard allowed else {good=0;return .video}
    if skip>0 {skip-=1;return .video}
    if good>=2 && confirmed && run<90 {return .quick}
    // Temporal coding normally alternates references and disposable frames.
    // Guess only where to spend CPU time. The actual bitstream decides.
    return afterBase ? .compare:.video
  }
  mutating func compare(_ candidate:RegionChoice?,video:Int,finished:Bool) -> Bool {
    guard let candidate, candidate.bytes.count+32 < video else {
      good=0
      if finished {
        discarded=min(discarded+1,5)
        skip=discarded<2 ? 0 : min(13,2*discarded-1)
      }
      return false
    }
    saved+=video-candidate.bytes.count
    discarded=0;skip=0
    if candidate.small && candidate.bytes.count*5 < video*4 {
      good=min(3,good+1)
      cost=video
    } else {good=0}
    count+=1
    if candidate.shift != .none {translated+=1}
    return true
  }
  mutating func quick(_ candidate:RegionChoice?) -> Bool {
    guard let candidate, candidate.small, good>=2, run<90, candidate.bytes.count+32<cost else {
      good=0;run=0
      return false
    }
    run+=1;count+=1;fast+=1
    return true
  }
  mutating func anchor(key:Bool) {
    if key {restart()}
    run=0
  }
}

// The raw reference is an independent snapshot. Holding a capture buffer
// across the next frame could starve ScreenCaptureKit's three-slot queue.
final class RegionSource {
  private var search=RegionSearch()
  private var source:CVPixelBuffer?
  private var epoch:UInt64=0,id:UInt64=0
  private var storedFocus=RegionFocus()

  func remember(_ input:CVPixelBuffer,epoch:UInt64,id:UInt64,focus:RegionFocus=RegionFocus()) {
    self.id=0
    storedFocus=focus
    let w=CVPixelBufferGetWidth(input),h=CVPixelBufferGetHeight(input)
    guard RegionPlanes.compatible(input,w,h) else {return}
    if source.map({ !RegionPlanes.compatible($0,w,h) }) ?? true {
      source=nil;search.reset()
      guard CVPixelBufferCreate(nil,w,h,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        nil,&source)==kCVReturnSuccess else {return}
    }
    guard let source,CVPixelBufferLockBaseAddress(input,.readOnly)==0 else {return}
    defer {CVPixelBufferUnlockBaseAddress(input,.readOnly)}
    guard CVPixelBufferLockBaseAddress(source,[])==0 else {return}
    defer {CVPixelBufferUnlockBaseAddress(source,[])}
    for p in 0...1 {
      guard let src=CVPixelBufferGetBaseAddressOfPlane(input,p),
            let dst=CVPixelBufferGetBaseAddressOfPlane(source,p) else {return}
      let a=CVPixelBufferGetBytesPerRowOfPlane(input,p),b=CVPixelBufferGetBytesPerRowOfPlane(source,p)
      let rows=h/(p+1)
      if a==w && b==w {memcpy(dst,src,w*rows)}
      else {for y in 0..<rows {memcpy(dst+y*b,src+y*a,w)}}
    }
    self.epoch=epoch
    self.id=id
  }

  func candidate(_ image:CVPixelBuffer,epoch:UInt64,parent:UInt64,quick:Bool,limit:Int,
                 focus:RegionFocus=RegionFocus()) -> RegionChoice? {
    guard self.id==parent, parent != 0, self.epoch==epoch,let source,
          let frame=search.frame(image,over:source,from:storedFocus,focus:focus,quick:quick) else {return nil}
    return RegionChoice.make(frame,quick:quick,limit:limit)
  }

  func discover(_ image:CVPixelBuffer,epoch:UInt64,parent:UInt64,focus:RegionFocus)->RegionProposal? {
    guard self.id==parent,parent != 0,self.epoch==epoch,let source else{return nil}
    return RegionProposal.observe(image,over:source,old:storedFocus,focus:focus)
  }

  struct Aperture {
    let layout:RegionLayout
    let patch:Data
  }
  func prepare(_ image:CVPixelBuffer,epoch:UInt64,parent:UInt64,focus:RegionFocus,
               proposal:RegionProposal,limit:Int)->Aperture? {
    guard self.id==parent,parent != 0,self.epoch==epoch,let source else{return nil}
    var layout=proposal.layout
    if focus.kind == .drag {
      // The source in the snapshot can have advanced while VT prepared
      // an encoder. Resolve the window against *this* immutable parent.
      guard storedFocus.press==focus.press,focus.press != 0,
            let before=storedFocus.window,let current=focus.window else{return nil}
      let w=proposal.screenW,h=proposal.screenH
      let a=storedFocus.scaled(before,w,h),b=focus.scaled(current,w,h)
      guard abs(a.width-b.width)<3,abs(a.height-b.height)<3 else{return nil}
      if layout.second != nil {
        let f=layout.first
        let old=RegionProposal.positioned(CGPoint(x:a.midX,y:a.midY),f.w,f.h,w,h)
        let fresh=RegionProposal.positioned(CGPoint(x:b.midX,y:b.midY),f.w,f.h,w,h)
        layout=RegionLayout(first:old,second:fresh)
      } else {
        // Preserve the chosen axis, including while changing direction.
        // Translate at most the short dimension to include BOTH positions.
        let f=layout.first
        let rect=a.union(b).insetBy(dx:-CGFloat(w)*0.033,dy:-CGFloat(h)*0.058)
          .offsetBy(dx:0,dy:CGFloat(h)*0.012)
          .intersection(CGRect(x:0,y:0,width:w,height:h))
        guard !rect.isEmpty else{return nil}
        func clamp(_ start:Int,_ size:Int,_ low:CGFloat,_ high:CGFloat,_ extent:Int)->Int {
          let lower=max(0,Int(high.rounded(.up))-size)
          let upper=min(Int(low.rounded(.down)),extent-size)
          if lower>upper {return max(0,min(extent-size,(lower+upper)/2)) & ~1}
          return min(max(start,lower),upper) & ~1
        }
        let x=clamp(f.x,f.w,rect.minX,rect.maxX,w)
        let y=clamp(f.y,f.h,rect.minY,rect.maxY,h)
        layout=RegionLayout(first:PixelArea(x,y,f.w,f.h),second:nil)
      }
    }
    guard let delta=search.frame(image,over:source,aperture:layout.first,secondary:layout.second),
          delta.pixels.count<=RegionMask.maximum else{return nil}
    if delta.areas.isEmpty {return Aperture(layout:layout,patch:Data())}
    let budget=focus.constrained ? min(9_216,max(1_050,limit/2)):
      min(14_336,max(1_050,limit*2/3))
    guard let extra=RegionChoice.make(delta,quick:false,limit:budget) else{return nil}
    return Aperture(layout:layout,patch:extra.bytes)
  }
}
