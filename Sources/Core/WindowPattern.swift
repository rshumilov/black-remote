import Foundation
import CoreVideo
import Accelerate

// A small, short-lived luminance signature of the *visible* image at
// mouse-down. It contains no identifiers and is never persisted or sent.
private struct LumaPatch {
  private struct Sample {
    let x: Int, y: Int, level: Int
  }
  private let coarse: [Sample], fine: [Sample]
  let width: Int, height: Int, screenWidth: Int, screenHeight: Int
  private let step: Int
  let offset: CGPoint

  init?(_ base: UnsafePointer<UInt8>, pitch: Int, width w: Int, height h: Int, rect: CGRect, window:CGPoint) {
    guard w >= 640, h >= 360, w <= 8192, h <= 8192, pitch >= w,
          rect.width >= 132, rect.height >= 88, rect.width <= CGFloat(w), rect.height <= CGFloat(h),
          CGRect(x:0,y:0,width:w,height:h).contains(rect) else { return nil }
    width = Int(rect.width.rounded())
    height = Int(rect.height.rounded())
    screenWidth = w; screenHeight = h
    let x0 = Int(rect.minX.rounded()), y0 = Int(rect.minY.rounded())
    guard x0 >= 0, y0 >= 0, x0+width <= w, y0+height <= h else { return nil }
    offset = CGPoint(x:CGFloat(x0)-window.x,y:CGFloat(y0)-window.y)
    let origin = base.advanced(by: x0+y0*pitch)
    let s = w<2200 ? 3 : min(12, max(4, (w+256)/480))
    step = s
    var anchors = [(Sample,Int)](), details = [Sample]()
    // Choose flat patches next to contrast for acquisition and sharper
    // details across the interior for the independent verification pass.
    let margin = max(16,s*2+1)
    let hop = max(2,s/2)
    for row in 0..<8 {
      let y1 = margin + (height-2*margin)*row/8
      let y2 = margin + (height-2*margin)*(row+1)/8
      for col in 0..<12 {
        let x1 = margin + (width-2*margin)*col/12
        let x2 = margin + (width-2*margin)*(col+1)/12
        var stable: Sample?, edge: Sample?
        var best = 0, sharp = 0
        for y in stride(from:y1, to:y2, by:hop) {
          for x in stride(from:x1, to:x2, by:hop) {
            let p = origin.advanced(by:x+y*pitch)
            let level = Int(p[0])
            let dx = abs(Int(p[-2])-Int(p[2]))
            let dy = abs(Int(p[-2*pitch])-Int(p[2*pitch]))
            let change = dx+dy
            if change > sharp {
              sharp = change
              edge = Sample(x:x,y:y,level:level)
            }
            let r = hop
            let spread = max(abs(Int(p[-r])-level),abs(Int(p[r])-level),
                             abs(Int(p[-pitch*r])-level),abs(Int(p[pitch*r])-level))
            if spread > 16 { continue }
            let a = s*2
            let difference = abs(level-Int(p[a]))+abs(level-Int(p[-a])) +
              abs(level-Int(p[pitch*a]))+abs(level-Int(p[-pitch*a])) - 5*spread
            if difference > best {
              best = difference
              stable = Sample(x:x,y:y,level:level)
            }
          }
        }
        if best > 38, let stable { anchors.append((stable,best)) }
        if sharp > 52, let edge {
          let i = edge.x+edge.y*pitch
          for (dx,dy) in [(-2,0),(2,0),(0,-2),(0,2)] {
            details.append(Sample(x:edge.x+dx,y:edge.y+dy,level:Int(origin[i+dx+dy*pitch])))
          }
        }
      }
    }
    guard anchors.count >= 8, details.count >= 56 else { return nil }
    coarse = anchors.sorted{$0.1 > $1.1}.prefix(24).map{$0.0}
    fine = details
  }

  // A wide search is intentional. A single missing network burst can
  // displace a window by hundreds of pixels or reverse its direction.
  func locate(_ base: UnsafePointer<UInt8>, pitch: Int) -> CGPoint? {
    guard pitch >= screenWidth else { return nil }
    let maxX = screenWidth-width, maxY = screenHeight-height
    var hits = [(score:Int,x:Int,y:Int)]()
    let limit = 24
    var cap = 80*coarse.count
    let anchors = coarse.map { ($0.x + $0.y*pitch,$0.level) }
    anchors.withUnsafeBufferPointer { list in
      let count = list.count
      for y in stride(from:0, through:maxY, by:step) {
        for x in stride(from:0, through:maxX, by:step) {
          let p = base.advanced(by:y*pitch+x)
          var error = 0
          for i in 0..<count {
            let point = list[i]
            error += min(96,abs(Int(p[point.0])-point.1))
            if error >= cap { break }
          }
          if error < cap {
            let at = hits.firstIndex(where: { $0.score > error }) ?? hits.count
            hits.insert((error,x,y),at:at)
            if hits.count > limit { hits.removeLast() }
            if hits.count == limit { cap = hits[limit-1].score }
          }
        }
      }
    }
    guard !hits.isEmpty else { return nil }
    let points = fine.map { ($0.x + $0.y*pitch,$0.level) }
    let radius = step
    var best = 27 * points.count
    var match: CGPoint?
    points.withUnsafeBufferPointer { list in
      let count = list.count
      for hit in hits {
        for y in max(0,hit.y-radius)...min(maxY,hit.y+radius) {
          for x in max(0,hit.x-radius)...min(maxX,hit.x+radius) {
            let p = base.advanced(by:y*pitch+x)
            var error = 0
            for i in 0..<count {
              let point = list[i]
              error += min(80,abs(Int(p[point.0])-point.1))
              if error >= best { break }
            }
            if error < best {
              best = error; match = CGPoint(x:x,y:y)
            }
          }
        }
        if best < 7*count { break }
      }
    }
    return match
  }

  // Compare gradients, not brightness. Near a display edge only compare
  // groups with all four neighbours inside the decoded image.
  func supports(_ origin:CGPoint,_ base:UnsafePointer<UInt8>,pitch:Int)->Bool {
    let ox=Int(origin.x+offset.x), oy=Int(origin.y+offset.y)
    var count=0, dot=0, energy=0
    for i in stride(from:0,to:fine.count,by:4) {
      let x=fine[i].x+ox+2,y=fine[i].y+oy
      guard x>=2,x+2<screenWidth,y>=2,y+2<screenHeight else { continue }
      let p=base.advanced(by:y*pitch+x)
      let a=fine[i].level-fine[i+1].level,b=fine[i+2].level-fine[i+3].level
      let c=Int(p[-2])-Int(p[2]),d=Int(p[-2*pitch])-Int(p[2*pitch])
      dot += a*c+b*d
      energy += a*a+b*b+c*c+d*d
      count += 1
    }
    return count>=max(9,fine.count/20) && energy>0 && 200*dot>=37*energy
  }
}

struct WindowPattern {
  let width:Int, height:Int, screenWidth:Int, screenHeight:Int
  private let patches:[LumaPatch]
  private let reference:LumaPatch
  private let title:TitleEdges
  let shadowAlpha:Float

  init?(_ base:UnsafePointer<UInt8>,pitch:Int,width w:Int,height h:Int,rect:CGRect,black:Int=16) {
    guard w>=640,h>=360,w<=8192,h<=8192,pitch>=w,
          rect.minX.isFinite,rect.minY.isFinite,rect.width>=280,rect.height>=180,
          rect.width<=CGFloat(w)*1.16,rect.height<=CGFloat(h)*1.16 else {return nil}
    let screen=CGRect(x:0,y:0,width:w,height:h)
    let box=CGRect(x:rect.minX.rounded(),y:rect.minY.rounded(),
                   width:rect.width.rounded(),height:rect.height.rounded())
    guard DragBounds.visible(box,in:screen) else {return nil}
    let visible=box.intersection(screen)
    func patch(_ region:CGRect) -> LumaPatch? {
      let r=region.intersection(screen)
      guard !r.isEmpty else { return nil }
      return LumaPatch(base,pitch:pitch,width:w,height:h,rect:r,window:box.origin)
    }
    func upper(_ fraction:CGFloat,_ y:CGFloat=0.02,
               _ width:CGFloat=0.38,_ height:CGFloat=0.28) -> LumaPatch? {
      let r=CGRect(x:box.minX+(fraction*box.width).rounded(),
                   y:box.minY+(y*box.height).rounded(),
                   width:(width*box.width).rounded(),height:(height*box.height).rounded())
      return patch(r)
    }
    let full=patch(visible)
    // The narrow central strip is useful when starting beyond one edge
    // and crossing the opposite one before the next encoded picture.
    let bands=[upper(0.31),upper(0.53),upper(0.09),upper(0.39,0.02,0.30,0.24),
               upper(0.43,0.02,0.14,0.26),upper(0.31,0.34)].compactMap{$0}
    guard let evidence=full ?? bands.first else {return nil}
    let wide=box.width>=0.80*screen.width || box.height>=0.78*screen.height || visible != box
    let complete=full.map{[$0]} ?? []
    patches=wide ? bands+complete : complete+bands
    reference=evidence
    title=TitleEdges(base,pitch,w,h,box)
    shadowAlpha=ShadowStrength.estimate(base,pitch,w,h,box,black:black)
    width=Int(box.width);height=Int(box.height)
    screenWidth=w;screenHeight=h
  }

  func locate(_ base: UnsafePointer<UInt8>,pitch:Int)->CGPoint? {
    guard pitch>=screenWidth else {return nil}
    let screen=CGRect(x:0,y:0,width:screenWidth,height:screenHeight)
    for candidate in patches {
      guard let point=candidate.locate(base,pitch:pitch) else {continue}
      let origin=CGPoint(x:point.x-candidate.offset.x,y:point.y-candidate.offset.y)
      let box=CGRect(origin:origin,size:CGSize(width:width,height:height))
      if DragBounds.visible(box,in:screen) && reference.supports(origin,base,pitch:pitch)
        && title.matches(base,pitch,origin) {
        return origin
      }
    }
    return nil
  }

  init?(image: CVPixelBuffer, rect: CGRect) {
    guard let signature: WindowPattern = Self.luma(image, { p,pitch,w,h in
      WindowPattern(p,pitch:pitch,width:w,height:h,rect:rect,
        black:CVPixelBufferGetPixelFormatType(image)==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 0:16)
    }) else { return nil }
    self = signature
  }
  func locate(_ image: CVPixelBuffer) -> CGRect? {
    Self.luma(image) { p,pitch,w,h in
      guard w==screenWidth, h==screenHeight, let pt=locate(p,pitch:pitch) else { return nil }
      return CGRect(origin:pt,size:CGSize(width:width,height:height))
    }
  }
  private static func luma<T>(_ image: CVPixelBuffer,
      _ use: (UnsafePointer<UInt8>,Int,Int,Int) -> T?) -> T? {
    let format = CVPixelBufferGetPixelFormatType(image)
    guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
          format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
          CVPixelBufferGetPlaneCount(image)==2,
          CVPixelBufferLockBaseAddress(image,.readOnly)==kCVReturnSuccess else {return nil}
    defer { CVPixelBufferUnlockBaseAddress(image,.readOnly) }
    guard let p = CVPixelBufferGetBaseAddressOfPlane(image,0) else {return nil}
    return use(p.assumingMemoryBound(to:UInt8.self),CVPixelBufferGetBytesPerRowOfPlane(image,0),
      CVPixelBufferGetWidthOfPlane(image,0),CVPixelBufferGetHeightOfPlane(image,0))
  }
}

// Screen coordinates live in the drawable's space for the whole gesture.
// Input dimensions may change. The anchor comes from the original press only.
extension WindowPattern {
  static func fits(_ image:CVPixelBuffer,_ layer:CGSize)->Bool {
    let w=Double(CVPixelBufferGetWidth(image)),h=Double(CVPixelBufferGetHeight(image))
    // The mirrored Mac can supply a slightly larger 2x raster. Matching
    // runs in that grid. remap() converts the result to drawable pixels.
    return layer.width>=640 && layer.height>=360 && layer.width*layer.height<=10_000_000
      && w>=640 && h>=360 && w<=8192 && h<=8192 && w*h<=10_000_000
      && w*h*5<=layer.width*layer.height*6
      && abs(w*layer.height/(h*layer.width)-1)<0.003
  }
  static func fromPress(_ original:CVPixelBuffer,_ bounds:DragBounds,matching w:Int,_ h:Int)->WindowPattern? {
    guard w>=640,h>=360,w<=8192,h<=8192,w*h<=10_000_000,bounds.valid else{return nil}
    let rect=bounds.rect(CGSize(width:w,height:h))
    if CVPixelBufferGetWidth(original)==w && CVPixelBufferGetHeight(original)==h {
      return WindowPattern(image:original,rect:rect)
    }
    return Self.luma(original){base,pitch,ow,oh in
      var src=vImage_Buffer(data:UnsafeMutableRawPointer(mutating:base),height:UInt(oh),width:UInt(ow),rowBytes:pitch)
      let memory=UnsafeMutablePointer<UInt8>.allocate(capacity:w*h)
      defer{memory.deallocate()}
      var dst=vImage_Buffer(data:memory,height:UInt(h),width:UInt(w),rowBytes:w)
      guard vImageScale_Planar8(&src,&dst,nil,vImage_Flags(kvImageNoFlags))==kvImageNoError else{return nil}
      return WindowPattern(memory,pitch:w,width:w,height:h,rect:rect,
        black:CVPixelBufferGetPixelFormatType(original)==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 0:16)
    }
  }
  func remap(_ image:CVPixelBuffer,bounds:DragBounds,home:CGRect,layer:CGSize)->CGRect? {
    guard Self.fits(image,layer),let box=locate(image)else{return nil}
    let s=CGSize(width:screenWidth,height:screenHeight)
    let anchor=bounds.rect(s)
    let dx=((box.minX-anchor.minX.rounded())*layer.width/s.width).rounded()
    let dy=((box.minY-anchor.minY.rounded())*layer.height/s.height).rounded()
    let output=home.offsetBy(dx:dx,dy:dy)
    return DragBounds.visible(output,in:CGRect(origin:.zero,size:layer)) ? output:nil
  }
}

// Corroborate a motion hypothesis independently of document scrolling.
// Only short-lived gradients from the visible part of the title bar.
private struct TitleEdges {
  private struct Point {
    let x:Int,y:Int,h:Int,v:Int
  }
  private let w:Int,h:Int
  private var pixels=[Point]()
  init(_ p:UnsafePointer<UInt8>,_ pitch:Int,_ w:Int,_ h:Int,_ box:CGRect){
    self.w=w;self.h=h
    let height=min(Int(0.085*box.height),Int(0.052*Double(h)))
    let radius=2, pad=5
    let x0=Int(box.minX),y0=Int(box.minY)
    let first=max(pad,pad-x0),end=min(Int(box.width)-pad,w-pad-x0)
    let top=max(pad,pad-y0),bottom=min(height-pad,h-pad-y0)
    guard pitch>=w,end-first>=120,bottom-top>=9 else{return}
    for row in 0..<2 {
      let y1=top+row*(bottom-top)/2,y2=top+(row+1)*(bottom-top)/2
      for col in 0..<36 {
        let x1=first+col*(end-first)/36,x2=first+(col+1)*(end-first)/36
        var best:Int=0,point:Point?
        for y in stride(from:y1,to:y2,by:2){
          for x in stride(from:x1,to:x2,by:2){
            let q=p.advanced(by:(y+y0)*pitch+x+x0)
            let dx=Int(q[-radius])-Int(q[radius]),dy=Int(q[-radius*pitch])-Int(q[radius*pitch])
            let contrast=dx*dx+dy*dy
            if contrast>best {point=Point(x:x,y:y,h:dx,v:dy);best=contrast}
          }
        }
        if best>30*30,let point{pixels.append(point)}
      }
    }
  }
  func evidence(_ p:UnsafePointer<UInt8>,_ pitch:Int,_ top:CGPoint)->(Int,Double,Double){
    let x=Int(top.x),y=Int(top.y)
    var dot=0,power=0,count=0,aligned=0
    for a in pixels {
      let u=a.x+x,v=a.y+y
      guard u>=4,u<w-4,v>=4,v<h-4 else{continue}
      let row=p.advanced(by:v*pitch+u)
      var best=Int.max,grad=(0,0)
      for k in -1...1{
        for l in -1...1{
          let q=row.advanced(by:k*pitch+l)
          let dx=Int(q[-2])-Int(q[2]),dy=Int(q[-pitch*2])-Int(q[pitch*2])
          let d=(dx-a.h)*(dx-a.h)+(dy-a.v)*(dy-a.v)
          if d<best {best=d;grad=(dx,dy)}
        }
      }
      let energy=a.h*a.h+a.v*a.v
      dot+=2*(a.h*grad.0+a.v*grad.1)
      power+=energy+grad.0*grad.0+grad.1*grad.1
      if best*3<energy {aligned+=1}
      count+=1
    }
    return (count,Double(dot)/Double(max(1,power)),Double(aligned)/Double(max(1,count)))
  }
  func matches(_ p:UnsafePointer<UInt8>,_ pitch:Int,_ origin:CGPoint)->Bool {
    let (count,correlation,aligned)=evidence(p,pitch,origin)
    return (count>=4 && correlation>0.57 && aligned>0.45)
      || (count==3 && correlation>0.82 && aligned>0.80)
  }
}

// Estimate one shadow per press in the already-visible luma plane.
// Test the inverse falloff against a smooth local backdrop. Reject high
// residuals (text, controls, neighboring windows). No captured pixels retained.
private enum ShadowStrength {
  static func estimate(_ p:UnsafePointer<UInt8>,_ pitch:Int,_ w:Int,_ h:Int,_ r:CGRect,
                       black:Int=16)->Float {
    let fallback:Float=0.70
    guard pitch>=w,w>=640,h>=360,r.width>120,r.height>90 else{return fallback}
    let scale=Double(w)/2816
    let full=[8.0,21,38,60,87,115,145]
    let alphas=[0.0,0.12,0.24,0.36,0.48,0.60,0.72,0.82,0.90]
    var estimates=[Int]()
    for k in 0..<4 {
      let vertical=k<2
      let axis=vertical ? w:h
      let origin=Int([r.minX,r.maxX,r.minY,r.maxY][k].rounded())
      let sign=k%2==0 ? -1:1
      let available=sign==1 ? axis-3-origin:origin-2
      let length=min(145,Double(available)/scale)
      guard length>=86 else{continue}
      let steps=full.map{$0*length/145}
      let distances=steps.map{max(3,Int(($0*scale).rounded()))}
      let along=distances.map{origin+sign*$0}
      guard along.allSatisfy({$0>1 && $0<axis-2}) else{continue}
      let pad=Int((78*scale).rounded())
      let start=max(2,Int(vertical ? r.minY:r.minX)+pad)
      let end=min((vertical ? h:w)-2,Int(vertical ? r.maxY:r.maxX)-pad)
      guard end-start>=48 else {continue}
      let offset=k==3 ? 32.5 : (k==2 ? -32.5:0.0)
      let shape=steps.map { d->Double in
        let z=(offset-d)/36.75
        return 0.5+0.5*tanh(0.79788456*z*(1+0.044715*z*z))
      }
      let inv=alphas.map { alpha in shape.map {1/(1-alpha*$0)} }
      let ray=vertical ? pitch:1
      for i in 0..<21 {
        let v=start+(end-start)*(i*2+1)/42
        var y=[Double]()
        for t in along {
          let a=p.advanced(by:vertical ? v*pitch+t:t*pitch+v)
          y.append(Double(Int(a[-ray])+Int(a[0])+Int(a[ray]))/3-Double(black))
        }
        guard y[6]>=19, y[6]<230, y[0]>4 else{continue}
        var pick=0, best=Double.infinity
        for f in inv.indices {
          let first=y[0]*inv[f][0],last=y[6]*inv[f][6]
          guard abs(first-last)<last*0.48+6 else{continue}
          let slope=(last-first)/(steps[6]-steps[0])
          var err=0.0
          for j in 1...5 {
            let line=first+(steps[j]-steps[0])*slope
            let d=line-y[j]*inv[f][j]
            err+=d*d
          }
          if err<best {best=err;pick=f}
        }
        if best<5*pow(1.8+0.038*y[6],2){estimates.append(pick)}
      }
    }
    guard estimates.count>=10 else {return fallback}
    estimates.sort()
    let mid=estimates[estimates.count/2]
    guard estimates.filter({abs($0-mid)<=1}).count*5>=estimates.count*3 else{return fallback}
    return mid<=2 ? 0:Float(alphas[mid])
  }
}
