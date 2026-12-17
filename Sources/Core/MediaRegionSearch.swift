import Foundation
import CoreVideo

// Positions are local to the source desktop, normalized to the captured
// extent with (0,0) at the top left. A cue can prioritize a search, never
// certify unchanged pixels or supersede a decoded reference.
struct RegionFocus {
  enum Kind:Int { case idle,hover,drag,wheel,transition }
  let kind:Kind
  let cursor:CGPoint?
  let press:UInt64
  let window:CGRect?
  let damage:[CGRect]
  let constrained:Bool
  init(kind:Kind = .idle,cursor:CGPoint? = nil,press:UInt64 = 0,window:CGRect? = nil,
       damage:[CGRect] = [],constrained:Bool = false) {
    self.kind=kind
    self.press=press
    self.constrained=constrained
    if let cursor,cursor.x.isFinite,cursor.y.isFinite,
       (0...1).contains(cursor.x),(0...1).contains(cursor.y) {self.cursor=cursor}
    else {self.cursor=nil}
    func usable(_ box:CGRect)->Bool {
      !box.isNull && !box.isEmpty && abs(box.minX)<3 && abs(box.minY)<3 &&
        box.width>0 && box.width<=3 && box.height>0 && box.height<=3
    }
    self.window=window.flatMap{usable($0) ? $0:nil}
    self.damage=Array(damage.prefix(48).filter(usable))
  }
  func scaled(_ r:CGRect,_ w:Int,_ h:Int)->CGRect {
    CGRect(x:r.minX*CGFloat(w),y:r.minY*CGFloat(h),
           width:r.width*CGFloat(w),height:r.height*CGFloat(h))
  }
  func scaledCursor(_ w:Int,_ h:Int)->CGPoint? {
    cursor.map { CGPoint(x:$0.x*CGFloat(w),y:$0.y*CGFloat(h)) }
  }
  func likelyRegion(_ w:Int,_ h:Int)->CGRect {
    let screen=CGRect(x:0,y:0,width:w,height:h)
    if let window,kind == .drag {return scaled(window,w,h).intersection(screen)}
    guard let p=scaledCursor(w,h) else{return screen}
    let r=CGFloat(min(w,h))
    var area=CGRect(x:p.x,y:p.y,width:0,height:0)
      .insetBy(dx:-r*0.13,dy:-r*0.10).intersection(screen)
    for d in damage {
      let b=scaled(d,w,h).intersection(screen)
      if b.width*b.height<screen.width*screen.height*0.76 && b.intersects(area) {
        area=area.union(b)
      }
    }
    return area
  }
}

// A match is a bandwidth hint, never permission to omit data. Every byte of
// both planes is verified against either the static or translated reference.
struct RegionSearch {
  private static let block=32
  private static let extent=512
  private var table=[Int32](repeating:0,count:4096)
  private var votes=[Int](repeating:0,count:extent*2+1)
  private var last=0
  private var lastX=0
  private var lastPress:UInt64=0
  private(set) var lastVector = PixelShift.none

  mutating func reset() {
    last=0;lastX=0;lastPress=0;lastVector = .none
    table.withUnsafeMutableBufferPointer { $0.update(repeating:0) }
  }

  // A few rows are enough to avoid building an index during typing. Skipping
  // a real shift merely sends literal changes or chooses the video encoder.
  private func hasMotion(_ a:RegionPlanes,_ b:RegionPlanes) -> Bool {
    guard a.w>=64 && a.h>=64 else {return false}
    var n=0,rows=0
    for y in stride(from:8,to:a.h,by:26) {
      let l=a.y+a.ys*y, r=b.y+b.ys*y
      var active=false
      for x in stride(from:16,to:a.w-15,by:96) {
        if memcmp(l+x,r+x,16) != 0 {
          n+=1;active=true
          if rows>=3 && n>=12 {return true}
        }
      }
      if active {rows+=1}
    }
    return false
  }

  @inline(__always)
  private func sample(_ p:UnsafeRawPointer,_ stride:Int) -> UInt64 {
    let lo=p.loadUnaligned(as:UInt64.self), hi=(p+stride*3+8).loadUnaligned(as:UInt64.self)
    // Repeated flat fills do not establish displacement.
    if lo == hi && lo == (lo & 255) &* 0x0101010101010101 {return 0}
    return (lo &* 0x9e3779b185ebca87) ^ (hi &* 0xc2b2ae3d27d4eb4f)
  }

  private mutating func vertical(_ a:RegionPlanes,_ b:RegionPlanes) -> Int {
    for i in votes.indices {votes[i]=0}
    var peak=0,best=0,matches=0
    let d=Self.extent
    // Rows and the probe origin are even in both planes. Each column has a
    // separate namespace, so identical columns cannot vote for one another.
    for x in stride(from:16,to:a.w-15,by:128) {
      let tag=Int32(x+1)<<16
      for y in stride(from:0,to:a.h-3,by:2) {
        let fingerprint=sample(a.y+y*a.ys+x,a.ys)
        if fingerprint != 0 {
          let bucket=Int((fingerprint >> 32 ^ fingerprint) & 4095)
          table[bucket]=tag|Int32(y)
        }
      }
      for y in stride(from:0,to:b.h-3,by:4) {
        let curr=b.y+b.ys*y+x
        let fingerprint=sample(curr,b.ys)
        guard fingerprint != 0 else {continue}
        let value=table[Int((fingerprint >> 32 ^ fingerprint)&4095)]
        guard value & ~0xffff == tag else {continue}
        let old=Int(value & 65535)
        let motion=y-old
        guard old+3<a.h,motion != 0,abs(motion)<=d,
              sample(a.y+old*a.ys+x,a.ys)==fingerprint,
              sample(a.y+y*a.ys+x,a.ys) != fingerprint else {continue}
        matches+=1
        votes[motion+d]+=1
        let score=votes[motion+d]
        if score>peak || (score==peak && motion==last) {best=motion;peak=score}
      }
    }
    return peak>=5 && peak*6>=matches ? best : 0
  }

  // Motion in the window interior is a rigid translation, including the
  // diagonal case. Use actual video samples, not the distance reported by
  // the pointer. Event coalescing and snapping can change that distance.
  private struct Probe {
    let x,y:Int
    let row:UInt64
    let line:UInt32
  }
  private struct Vector:Hashable {
    let x,y:Int
    init(_ x:Int,_ y:Int){self.x=x;self.y=y}
    var moving:Bool {x != 0 || y != 0}
    func supports(_ p:Probe,_ a:RegionPlanes)->Bool {
      let u=p.x-x,v=p.y-y
      guard u>=0,v>=0,u+8<=a.w,v+2<a.h else{return false}
      let l=a.y+v*a.ys+u
      return l.loadUnaligned(as:UInt64.self)==p.row &&
        (l+2*a.ys+2).loadUnaligned(as:UInt32.self)==p.line
    }
  }
  private func motion(_ a:RegionPlanes,_ b:RegionPlanes,_ old:RegionFocus,
                      _ focus:RegionFocus)->(Int,Int)? {
    guard focus.kind == .drag,focus.press != 0,a.w>=128,a.h>=96 else{return nil}
    let screen=CGRect(x:0,y:0,width:a.w,height:a.h)
    let estimate=focus.likelyRegion(a.w,a.h)
    let roi=estimate.insetBy(dx:-80,dy:-72).intersection(screen)
    guard !roi.isEmpty,roi.width>=64,roi.height>=32 else{return nil}
    let left=max(0,Int(roi.minX)) & ~1, top=max(0,Int(roi.minY)) & ~1
    let right=min(a.w-8,Int(roi.maxX)-8),bottom=min(a.h-3,Int(roi.maxY)-3)
    let stepx=max(32,((right-left)/8) & ~1)
    let stepy=max(22,((bottom-top)/6) & ~1)
    var probes=[Probe]()
    probes.reserveCapacity(64)
    // One textured, changed 8x3 patch per part of the suspected window.
    // This is a sample grid only. No grid coordinates go on the wire.
    for sy in stride(from:top,to:bottom,by:stepy) {
      for sx in stride(from:left,to:right,by:stepx) {
        var pick:Probe?,strength=21
        for y in stride(from:sy,to:min(bottom,sy+stepy),by:10) {
          let cur=b.y+y*b.ys,base=a.y+y*a.ys
          for x in stride(from:sx,to:min(right,sx+stepx),by:12) {
            let value=(cur+x).loadUnaligned(as:UInt64.self)
            if value == (base+x).loadUnaligned(as:UInt64.self) {continue}
            let first=Int(value & 255),middle=Int((value>>32)&255),end=Int(value>>56)
            let contrast=max(abs(first-middle),abs(middle-end),abs(first-end))
            guard contrast>strength else{continue}
            strength=contrast
            pick=Probe(x:x,y:y,row:value,line:(cur+x+2+2*b.ys).loadUnaligned(as:UInt32.self))
          }
        }
        if let pick {probes.append(pick)}
      }
    }
    guard probes.count>=4 else{return nil}
    var seeds=[Vector]()
    func guess(_ dx:CGFloat,_ dy:CGFloat) {
      let d=Vector(Int((dx/2).rounded())*2,Int((dy/2).rounded())*2)
      if d.moving && !seeds.contains(d) {seeds.append(d)}
    }
    if old.press==focus.press {
      if let p=focus.window,let q=old.window {
        guess((p.minX-q.minX)*CGFloat(a.w),(p.minY-q.minY)*CGFloat(a.h))
      }
      if let p=focus.cursor,let q=old.cursor {
        guess((p.x-q.x)*CGFloat(a.w),(p.y-q.y)*CGFloat(a.h))
      }
    }
    if lastPress==focus.press {guess(CGFloat(lastX),CGFloat(last))}
    var best=Vector(0,0),high=0,second=0
    var seen=Set<Vector>()
    func score(_ d:Vector) {
      guard d.moving,seen.count<76,seen.insert(d).inserted else{return}
      var n=0
      for p in probes where d.supports(p,a) {n+=1}
      if n>high {second=high;high=n;best=d}
      else {second=max(second,n)}
    }
    for v in seeds {score(v)}
    if high>=6 && high*3>=probes.count*2 && high>second*2 {return (best.x,best.y)}
    // A narrow search around the input estimate resolves downsampling,
    // native snapping, and advancement by a different input event.
    let center=seeds.first ?? Vector(0,0)
    let radius=focus.constrained ? 108:176
    for k in 0..<min(20,probes.count) {
      let p=probes[k*probes.count/min(probes.count,20)]
      let ox=p.x-center.x,oy=p.y-center.y
      var hits=0
      rows: for y in stride(from:max(0,oy-radius),to:min(a.h-2,oy+radius+1),by:2) {
        let base=a.y+y*a.ys
        for x in stride(from:max(0,ox-radius),to:min(a.w-7,ox+radius+1),by:2) {
          guard (base+x).loadUnaligned(as:UInt64.self)==p.row,
                (base+x+2+2*a.ys).loadUnaligned(as:UInt32.self)==p.line else{continue}
          score(Vector(p.x-x,p.y-y))
          hits+=1
          if hits>=6 {break rows}
        }
      }
      if high>=6,high*2>=probes.count,high>=second*2+1 {return (best.x,best.y)}
    }
    return high>=4 && high*5>=probes.count && high>=second+2 ? (best.x,best.y):nil
  }

  private func extentOfShift(_ a:RegionPlanes,_ b:RegionPlanes,_ dx:Int,_ dy:Int) -> PixelShift {
    guard dx != 0 || dy != 0 else {return .none}
    let top=max(0,dy),bottom=min(a.h,a.h+dy)
    let x0=max(0,dx),x1=min(a.w,a.w+dx)
    guard bottom-top>=24,x1-x0>=56 else{return .none}
    var left=a.w,right=0,first=bottom,last=0,valid=0
    // Rows outside the overlap (including the new strip) are never copied.
    for y in stride(from:top,to:bottom,by:4) {
      let old=a.y+y*a.ys, moved=a.y+(y-dy)*a.ys, new=b.y+y*b.ys
      var l=a.w,r=0
      for x in stride(from:x0,to:x1-7,by:8) {
        let curr=(new+x).loadUnaligned(as:UInt64.self)
        if curr != (old+x).loadUnaligned(as:UInt64.self) &&
           curr == (moved+(x-dx)).loadUnaligned(as:UInt64.self) {
          l=min(l,x);r=x+8
        }
      }
      if r-l>=24 {
        left=min(left,l);right=max(right,r)
        first=min(first,y);last=min(bottom,y+4);valid+=1
      }
    }
    guard valid>=5,right-left>=56,last-first>=24 else {return .none}
    let near=max(top,first-4)
    return PixelShift(area:PixelArea(left,near,right-left,last-near),dx:dx,dy:dy)
  }

  private struct Changes {
    var ranges=[PixelArea]()
    var raw=0
    mutating func add(_ x:Int,_ y:Int,_ end:Int,_ endY:Int) -> Bool {
      let box=PixelArea(x,y,end-x,endY-y)
      // Coalesce across adjacent rows, but never across intervening clean rows.
      for i in ranges.indices.reversed() {
        let p=ranges[i]
        if p.endY==y && p.x==x && p.endX==end {
          ranges[i]=PixelArea(x,p.y,p.w,endY-p.y)
          raw+=box.bytes
          return raw<=RegionFrame.maxBytes
        }
      }
      raw+=box.bytes
      guard ranges.count<RegionFrame.maxAreas,raw<=RegionFrame.maxBytes else {return false}
      ranges.append(box)
      return true
    }
  }
  @inline(__always)
  private func equal(_ a:RegionPlanes,_ b:RegionPlanes,_ x:Int,_ y:Int,_ w:Int,_ h:Int,
                     _ dx:Int,_ dy:Int) -> Bool {
    let p=a.y+(y-dy)*a.ys+(x-dx), q=b.y+y*b.ys+x
    for j in 0..<h where memcmp(p+j*a.ys,q+j*b.ys,w) != 0 {return false}
    let u=a.uv+((y-dy)/2)*a.cs+(x-dx), v=b.uv+(y/2)*b.cs+x
    for j in 0..<(h/2) where memcmp(u+j*a.cs,v+j*b.cs,w) != 0 {return false}
    return true
  }

  private func compare(_ a:RegionPlanes,_ b:RegionPlanes,_ x0:Int,_ x1:Int,_ y:Int,_ h:Int,
                       _ dx:Int,_ dy:Int,_ result:inout Changes) -> Bool {
    if x1<=x0 || equal(a,b,x0,y,x1-x0,h,dx,dy) {return true}
    var start = -1, end=0
    for x in stride(from:x0,to:x1,by:Self.block) {
      let width=min(x1-x,Self.block)
      if !equal(a,b,x,y,width,h,dx,dy) {
        if start<0 {start=x}
        end=x+width
      } else if start>=0 && x-end>=Self.block {
        if !result.add(start,y,end,y+h) {return false}
        start = -1
      }
    }
    return start<0 || result.add(start,y,end,y+h)
  }

  // The same traversal supports translated content and an independently
  // supplied video aperture. For an aperture the interior is provided by
  // the corresponding picture, and every pixel outside is still verified.
  private func changes(_ a:RegionPlanes,_ b:RegionPlanes,_ move:PixelShift,
                       aperture:PixelArea?=nil,secondary:PixelArea?=nil) -> [PixelArea]? {
    var found=Changes()
    let r=aperture ?? move.area
    guard move.fits(a.w,a.h),aperture==nil || r.fits(a.w,a.h) else{return nil}
    if let secondary {
      guard aperture != nil, secondary.fits(a.w,a.h) else{return nil}
      let boxes = r.x<secondary.x ? [r,secondary]:[secondary,r]
      var y=0
      while y<a.h {
        var end=min(a.h,y+8)
        for p in boxes {
          if p.y>y {end=min(end,p.y)}
          if p.endY>y {end=min(end,p.endY)}
        }
        var x=0
        for p in boxes where p.y<=y && y<p.endY {
          if x<p.x && !compare(a,b,x,p.x,y,end-y,0,0,&found) {return nil}
          x=max(x,p.endX)
        }
        if x<a.w && !compare(a,b,x,a.w,y,end-y,0,0,&found) {return nil}
        y=end
      }
      return found.ranges
    }
    var y=0
    while y<a.h {
      let bottom=y<r.y ? r.y : (y<r.endY ? r.endY : a.h)
      let h=min(8,bottom-y)
      if y>=r.y && y<r.endY {
        guard compare(a,b,0,r.x,y,h,0,0,&found),
              aperture != nil || compare(a,b,r.x,r.endX,y,h,move.dx,move.dy,&found),
              compare(a,b,r.endX,a.w,y,h,0,0,&found) else {return nil}
      } else {
        guard compare(a,b,0,a.w,y,h,0,0,&found) else {return nil}
      }
      y+=h
    }
    return found.ranges
  }

  mutating func frame(_ current:CVPixelBuffer,over base:CVPixelBuffer,
                      from old:RegionFocus=RegionFocus(),focus:RegionFocus=RegionFocus(),
                      aperture:PixelArea?=nil,secondary:PixelArea?=nil,quick:Bool=false) -> RegionFrame? {
    lastVector = .none
    let w=CVPixelBufferGetWidth(base), h=CVPixelBufferGetHeight(base)
    guard base !== current, RegionPlanes.compatible(base,w,h),RegionPlanes.compatible(current,w,h),
          CVPixelBufferLockBaseAddress(base,.readOnly)==0 else {return nil}
    defer { CVPixelBufferUnlockBaseAddress(base,.readOnly) }
    guard CVPixelBufferLockBaseAddress(current,.readOnly)==0 else {return nil}
    defer { CVPixelBufferUnlockBaseAddress(current,.readOnly) }
    guard let a=RegionPlanes(base),let b=RegionPlanes(current) else {return nil}
    var shift=PixelShift.none
    if aperture==nil,!quick,focus.kind != .transition,hasMotion(a,b) {
      if let (dx,dy)=motion(a,b,old,focus) {
        shift=extentOfShift(a,b,dx,dy)
      } else if focus.kind != .drag && focus.kind != .hover {
        shift=extentOfShift(a,b,0,vertical(a,b))
      }
      last=shift.dy;lastX=shift.dx;lastPress=focus.press
    }
    lastVector=shift
    guard let boxes=changes(a,b,shift,aperture:aperture,secondary:secondary),
          !boxes.isEmpty || shift != .none || aperture != nil,
          let bytes=b.extract(boxes) else {return nil}
    var delta=RegionFrame(width:w,height:h,shift:shift,areas:boxes,pixels:bytes)
    if shift == .none,bytes.count>=128,bytes.count<=RegionMask.maximum {
      delta.basis=a.extract(boxes)
    }
    return delta
  }
}
