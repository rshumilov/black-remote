import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

// A proposal is derived from connected horizontal runs of changed pixels.
// It is intentionally approximate. Before encoding, verify both full planes
// outside the chosen area against the immutable source in RegionSearch.
struct RegionProposal {
  let kind:RegionFocus.Kind
  let press:UInt64
  let screenW,screenH:Int
  let layout:RegionLayout
  let active:PixelArea
  let fraction:Double
  private struct Island {
    var area:CGRect
    var evidence:Int
  }

  static func positioned(_ center:CGPoint,_ dw:Int,_ dh:Int,_ w:Int,_ h:Int)->PixelArea {
    let x=max(0,min(w-dw,Int(center.x.rounded())-dw/2)) & ~1
    let y=max(0,min(h-dh,Int(center.y.rounded())-dh/2)) & ~1
    return PixelArea(x,y,dw,dh)
  }
  static func sized(_ box:CGRect,_ w:Int,_ h:Int,step:Int=64)->PixelArea {
    let dw=min(w,max(128,((Int(ceil(box.width))+step-1)/step)*step))
    let dh=min(h,max(96,((Int(ceil(box.height))+step-1)/step)*step))
    return positioned(CGPoint(x:box.midX,y:box.midY),dw,dh,w,h)
  }
  func accepts(_ focus:RegionFocus,_ w:Int,_ h:Int)->Bool {
    guard focus.kind==kind,screenW==w,screenH==h,
          let p=focus.scaledCursor(w,h) else{return false}
    if kind == .drag {return focus.press != 0 && focus.press==press && focus.window != nil}
    let a=layout.first
    return CGRect(x:a.x,y:a.y,width:a.w,height:a.h).insetBy(dx:-96,dy:-96).contains(p)
  }
  static func observe(_ current:CVPixelBuffer,over source:CVPixelBuffer,
                      old:RegionFocus,focus:RegionFocus)->RegionProposal? {
    let w=CVPixelBufferGetWidth(current),h=CVPixelBufferGetHeight(current)
    guard focus.kind != .transition,focus.kind != .idle,let point=focus.scaledCursor(w,h),
          w>=320,h>=200,RegionPlanes.compatible(current,w,h),RegionPlanes.compatible(source,w,h),
          source !== current else{return nil}
    let screen=CGRect(x:0,y:0,width:w,height:h)
    if focus.kind == .drag {
      guard let r=focus.window,let prior=old.window,old.press==focus.press,focus.press>0 else{return nil}
      let rect=focus.scaled(r,w,h),start=old.scaled(prior,w,h)
      guard abs(start.width-rect.width)<3,abs(start.height-rect.height)<3,
            rect.width>=192,rect.height>=96,rect.intersects(screen),
            abs(start.minX-rect.minX)+abs(start.minY-rect.minY)>2 else{return nil}
      // Leave room for antialiased corners and the soft macOS shadow.
      // Two coherent regions may be separated by a large untouched gap.
      let first=sized(start.insetBy(dx:-188,dy:-152),w,h)
      let other=positioned(CGPoint(x:rect.midX,y:rect.midY),first.w,first.h,w,h)
      var layout=RegionLayout(first:first,second:other)
      // If the two padded windows cost more than their entire corridor,
      // use one continuous band. This preserves cross-frame prediction of
      // all of the background, including a translucent macOS window shadow.
      let ah=min((h*3/4)&(~31),((Int(ceil(start.height))+h*27/100+63)/64)*64)
      let aw=min((w*3/4)&(~31),((Int(ceil(start.width))+w*21/100+63)/64)*64)
      var center=CGPoint(x:start.midX,y:start.midY+CGFloat(h)*0.02)
      // Follow the nearest screen edge only where there is no room
      // for another full shadow between that edge and the window.
      if start.minY<CGFloat(h)*0.16 {center.y=CGFloat(ah)/2}
      if start.maxY>CGFloat(h)*0.86 {center.y=CGFloat(h)-CGFloat(ah)/2}
      let wide=positioned(center,w,ah,w,h)
      let tall=positioned(center,aw,h,w,h)
      let horizontal=ah>=Int(ceil(start.height))+h/12
      let vertical=aw>=Int(ceil(start.width))+w/12
      guard horizontal || vertical || layout.fits(w,h) else{return nil}
      // Compare the travel allowed on the narrow axis with the actual
      // direction of the gesture. Pixel count alone prefers a vertical
      // slice by less than 1% even when the pointer moves across its width.
      let dx=abs(rect.minX-start.minX),dy=abs(rect.minY-start.minY)
      let sideSlack=max(1,CGFloat(aw)-start.width-CGFloat(w)*0.05)
      let downSlack=max(1,CGFloat(ah)-start.height-CGFloat(h)*0.08)
      let across=Double(wide.bytes)*(1+min(2.0,4.0*Double(dy/downSlack)))
      let along=Double(tall.bytes)*(1+min(2.0,4.0*Double(dx/sideSlack)))
      let preferAcross=horizontal && (!vertical || across<=along ||
        (dx>=dy && wide.bytes*10<=tall.bytes*11))
      let strip=preferAcross ? wide:tall
      if !layout.fits(w,h) || strip.bytes<=first.bytes*2 {
        layout=RegionLayout(first:strip,second:nil)
      }
      guard layout.fits(w,h) else{return nil}
      return RegionProposal(kind:.drag,press:focus.press,screenW:w,screenH:h,layout:layout,
                            active:other,fraction:Double(layout.width*layout.height)/Double(w*h))
    }
    guard CVPixelBufferLockBaseAddress(source,.readOnly)==0 else{return nil}
    defer {CVPixelBufferUnlockBaseAddress(source,.readOnly)}
    guard CVPixelBufferLockBaseAddress(current,.readOnly)==0 else{return nil}
    defer {CVPixelBufferUnlockBaseAddress(current,.readOnly)}
    guard let a=RegionPlanes(source),let b=RegionPlanes(current) else{return nil}
    var clusters=[Island](),changed=0
    let maxGap=focus.kind == .wheel ? 100:48
    let pitch=8
    func add(_ start:Int,_ right:Int,_ y:Int,_ votes:Int)->Bool {
      let band=CGRect(x:start,y:y,width:right-start,height:min(pitch,h-y))
      var area=band,weight=votes
      let fuzz=CGFloat(maxGap/2)
      for k in clusters.indices.reversed() {
        let q=clusters[k]
        if q.area.maxY+24>=CGFloat(y) && q.area.insetBy(dx:-fuzz,dy:-24).intersects(area) {
          area=area.union(q.area);weight+=q.evidence;clusters.remove(at:k)
        }
      }
      clusters.append(Island(area:area,evidence:weight))
      return clusters.count<=96
    }
    for y in stride(from:0,to:h,by:pitch) {
      let first=a.y+y*a.ys,second=b.y+y*b.ys
      if memcmp(first,second,w)==0 {continue}
      var left = -1,right=0,n=0
      for x in stride(from:(y/8)%4*2,to:w-7,by:12) {
        if (first+x).loadUnaligned(as:UInt64.self) != (second+x).loadUnaligned(as:UInt64.self) {
          if left>=0,x-right>maxGap {
            guard add(left,right,y,n) else{return nil}
            left = -1;n=0
          }
          if left<0 {left=x}
          right=x+8;n+=1;changed+=1
        }
      }
      if left>=0 && !add(left,right,y,n) {return nil}
    }
    guard changed>=36,changed*12*pitch*10<w*h*7 else{return nil}
    let cue=focus.likelyRegion(w,h)
    var best=0.0,primary=CGRect.null
    for item in clusters {
      let a=item.area
      let dx=max(0,a.minX-point.x,point.x-a.maxX)
      let dy=max(0,a.minY-point.y,point.y-a.maxY)
      let penalty=Double(dx*dx+dy*dy)/Double(max(1,min(w,h)*min(w,h)))
      let weight=Double(item.evidence)*(cue.intersects(a) ? 1.5:1.0)/(1+36*penalty)
      if weight>best {best=weight;primary=a}
    }
    guard !primary.isNull,best>22 else{return nil}
    let wheel=focus.kind == .wheel
    let radius:CGFloat=wheel ? 176:96
    guard primary.insetBy(dx:-radius,dy:-radius).contains(point) else{return nil}
    // Include disjoint letters and icons belonging to the same interaction,
    // but keep a remote clock, menu or status update as an independent patch.
    for _ in 0..<2 {
      for q in clusters where q.evidence>=4 {
        if primary.insetBy(dx:wheel ? -178:-72,dy:wheel ? -58:-32).intersects(q.area) {
          primary=primary.union(q.area)
        }
      }
    }
    let active=sized(primary,w,h,step:8)
    var box=primary
    if wheel {
      for dirty in focus.damage {
        let r=focus.scaled(dirty,w,h).intersection(screen)
        guard !r.isEmpty,r.intersects(primary),r.contains(point),
              r.width*r.height<=screen.width*screen.height*0.46 else{continue}
        let extended=box.union(r)
        if extended.width*extended.height<=primary.width*primary.height*1.65 {
          box=extended
        }
      }
      box=box.insetBy(dx:-52,dy:-56)
    } else {
      // Let an edge control expand in either direction while the pointer
      // traverses it. Bound the apron by screen size and observed footprint.
      let padX=max(68,min(CGFloat(w)*0.18,primary.width*0.72))
      let padY=max(44,min(CGFloat(h)*0.10,primary.height*0.65))
      // A magnifying edge control moves along the edge. Preserve a
      // stable canvas as the pointer crosses individual icons, including
      // their label bubbles. The opposite edge still uses exact patches.
      if point.y>screen.maxY*0.84 && primary.maxY>screen.maxY*0.90 {
        let depth=max(screen.height*0.22,screen.maxY-primary.minY+56)
        box=CGRect(x:0,y:screen.maxY-depth,width:screen.width,height:depth)
      } else if point.y<screen.maxY*0.10 && primary.minY<screen.maxY*0.06 {
        let depth=max(screen.height*0.10,primary.maxY+52)
        box=CGRect(x:0,y:0,width:screen.width,height:depth)
      } else if point.x>screen.maxX*0.9 && primary.maxX>screen.maxX*0.93 {
        let depth=max(screen.width*0.15,screen.maxX-primary.minX+56)
        box=CGRect(x:screen.maxX-depth,y:0,width:depth,height:screen.height)
      } else if point.x<screen.maxX*0.1 && primary.minX<screen.maxX*0.07 {
        let depth=max(screen.width*0.15,primary.maxX+56)
        box=CGRect(x:0,y:0,width:depth,height:screen.height)
      } else {box=box.insetBy(dx:-padX,dy:-padY)}
    }
    let area=sized(box.intersection(screen),w,h,step:64)
    var layout=RegionLayout(first:area,second:nil)
    guard layout.fits(w,h),area.w*area.h*10<w*h*(wheel ? 6:4) else{return nil}
    if wheel,!focus.constrained {
      // A scrolling column and an animation can change independently.
      // A second island cannot use an unbounded exact side patch. Pack
      // both into the existing negotiated video canvas if it is cheaper.
      let first=CGRect(x:area.x,y:area.y,width:area.w,height:area.h)
      if let other=clusters.filter({$0.evidence>=96 && !first.intersects($0.area)})
          .max(by:{$0.evidence<$1.evidence}) {
        let extra=other.area.insetBy(dx:-32,dy:-32).intersection(screen)
        let joint=sized(first.union(extra),w,h)
        let combined=RegionLayout(first:joint,second:nil)
        let tile=positioned(CGPoint(x:extra.midX,y:extra.midY),area.w,area.h,w,h)
        let pair=RegionLayout(first:area,second:tile)
        let both=CGRect(x:tile.x,y:tile.y,width:tile.w,height:tile.h).contains(extra)
        let separate=both && pair.fits(w,h) && !tile.intersects(area) &&
          pair.width*pair.height*10<=w*h*6
        if separate && joint.bytes>area.bytes*2 {
          layout=pair
        } else if combined.fits(w,h),joint.w*joint.h*10<=w*h*6,
                  joint.bytes<=area.bytes*2 {
          layout=combined
        }
      }
    }
    return RegionProposal(kind:focus.kind,press:0,screenW:w,screenH:h,layout:layout,
                          active:active,fraction:Double(layout.width*layout.height)/Double(w*h))
  }
}

// The desktop is the reference. One or two moving rectangles are packed
// into a separate hardware video stream. Its first picture is independently
// decodable. Discarding the stream has no effect on the desktop decoder.
struct RegionLayout:Equatable {
  let first:PixelArea
  let second:PixelArea?
  var stacked:Bool {second != nil && first.h<=2048}
  var width:Int {first.w * ((second != nil && !stacked) ? 2:1)}
  var height:Int {first.h * (stacked ? 2:1)}
  var count:Int {second==nil ? 1:2}
  var parts:[PixelArea] {if let second {return [first,second]};return [first]}
  func fits(_ w:Int,_ h:Int)->Bool {
    guard first.fits(w,h),first.w>=96,first.h>=64,RegionFrame.validSize(width,height) else{return false}
    if let second {
      guard second.w==first.w,second.h==first.h,second.fits(w,h) else{return false}
    }
    return width*height*4<=w*h*3
  }
  func sameCanvas(_ other:RegionLayout)->Bool {
    first.w==other.first.w && first.h==other.first.h && count==other.count
  }
  func write(from image:CVPixelBuffer,into output:CVPixelBuffer,packing:Bool)->Bool {
    let desktop=packing ? image:output
    guard fits(CVPixelBufferGetWidth(desktop),CVPixelBufferGetHeight(desktop)),
          RegionPlanes.compatible(packing ? output:image,width,height),
          image !== output,CVPixelBufferLockBaseAddress(image,.readOnly)==0 else{return false}
    defer {CVPixelBufferUnlockBaseAddress(image,.readOnly)}
    guard CVPixelBufferLockBaseAddress(output,[])==0 else{return false}
    defer {CVPixelBufferUnlockBaseAddress(output,[])}
    guard RegionPlanes(image) != nil,RegionPlanes(output) != nil else{return false}
    for (i,r) in parts.enumerated() {
      let left=stacked ? 0 : i*first.w, top=stacked ? i*first.h : 0
      for p in 0...1 {
        let scale=p+1
        guard let src=CVPixelBufferGetBaseAddressOfPlane(image,p),
              let dst=CVPixelBufferGetBaseAddressOfPlane(output,p) else{return false}
        let a=CVPixelBufferGetBytesPerRowOfPlane(image,p),b=CVPixelBufferGetBytesPerRowOfPlane(output,p)
        let x=packing ? r.x:left,y=(packing ? r.y:top)/scale
        let u=packing ? left:r.x,v=(packing ? top:r.y)/scale
        for j in 0..<(r.h/scale) {memcpy(dst+(v+j)*b+u,src+(y+j)*a+x,r.w)}
      }
    }
    if packing {CVBufferPropagateAttachments(image,output)}
    return true
  }
}

struct RegionVideo {
  static let magic:UInt32=0x42525632 // BRV2
  struct Dependency {
    let reference:UInt64
    let needed:Bool
  }
  let width,height:Int
  let layout:RegionLayout
  let changes:RegionFrame?
  let picture:Picture

  // Read only the part needed by the existing packet reorder queue. The
  // full payload is parsed on the decoder queue before any surface changes.
  static func dependency(_ data:Data)->Dependency? {
    guard data.count>=32,data.number(0) as UInt32 == magic else{return nil}
    let tag=data[data.startIndex+9]
    return Dependency(reference:data.number(12),needed:tag&2==0)
  }
  static func payload(_ picture:Picture,layout:RegionLayout,width:Int,height:Int,
                      patch:Data,limit:Int)->Data? {
    guard picture.codec == .hevc,!picture.isRegion,!picture.recovery,
          picture.intra == (picture.parent==0),layout.fits(width,height) else{return nil}
    let encoded=picture.data
    let size=24+8*layout.count+patch.count+encoded.count
    guard size<=min(limit,RegionFrame.maxPacket),patch.count<=RegionFrame.maxPacket else{return nil}
    var b=Data(capacity:size)
    b.put(magic);b.put(UInt16(width));b.put(UInt16(height))
    b.append(UInt8(layout.count));b.append((picture.intra ? 1:0) | (picture.disposable ? 2:0))
    b.put(UInt16(0));b.put(picture.parent);b.put(UInt32(patch.count))
    for a in layout.parts {b.put(UInt16(a.x));b.put(UInt16(a.y));b.put(UInt16(a.w));b.put(UInt16(a.h))}
    b.append(patch);b.append(encoded)
    return b
  }
  static func read(_ frame:Picture,reference:CVPixelBuffer)->RegionVideo? {
    let data=frame.payload
    guard frame.isRegion,frame.disposable,data.count<=RegionFrame.maxPacket,
          let dependency=dependency(data),data.number(10) as UInt16 == 0 else{return nil}
    let w=Int(data.number(4) as UInt16),h=Int(data.number(6) as UInt16)
    let count=Int(data[data.startIndex+8]),flags=data[data.startIndex+9]
    let offset=24+8*count,length=Int(data.number(20) as UInt32)
    guard (1...2).contains(count),flags<=2,RegionPlanes.compatible(reference,w,h),
          offset<=data.count, length<data.count-offset,dependency.reference<frame.id else{return nil}
    func area(_ i:Int)->PixelArea {
      PixelArea(Int(data.number(i) as UInt16),Int(data.number(i+2) as UInt16),
                Int(data.number(i+4) as UInt16),Int(data.number(i+6) as UInt16))
    }
    let layout=RegionLayout(first:area(24),second:count==2 ? area(32):nil)
    guard layout.fits(w,h) else{return nil}
    var patch:RegionFrame?
    if length != 0 {
      let raw=data.dropFirst(offset).prefix(length)
      guard let delta=RegionFrame.unpack(raw,width:w,height:h),delta.shift == .none,
            !delta.areas.contains(where:{r in layout.parts.contains(where:{$0.intersects(r)})}) else{return nil}
      patch=delta
    }
    let unit=data.dropFirst(offset+length)
    guard unit.first==Codec.hevc.rawValue,let pic=Picture(unit),!pic.recovery,!pic.isRegion,
          pic.captureTime==0,pic.sendTime==0,pic.afterInput==0,
          pic.epoch==frame.epoch,pic.id==frame.id,pic.parent==dependency.reference,
          pic.intra == (flags&1 != 0),pic.disposable == !dependency.needed,
          pic.intra == (dependency.reference==0) else{return nil}
    if pic.intra {
      guard Picture.validHEVCSetup(pic.params),let desc=pic.format() else{return nil}
      let size=CMVideoFormatDescriptionGetDimensions(desc)
      guard size.width==layout.width,size.height==layout.height else{return nil}
    }
    return RegionVideo(width:w,height:h,layout:layout,changes:patch,picture:pic)
  }
}

extension Picture {
  var regionDependency:RegionVideo.Dependency? {
    isRegion ? RegionVideo.dependency(payload):nil
  }
  var maySupersede:Bool {disposable && regionDependency?.needed != true}
}

// Decoding is serial relative to the other receiver jobs. The output buffer
// is private until both planes of every part have been copied successfully.
final class RegionVideoDecoder {
  private var decoder=Decoder()
  let primer=RegionSeedReceiver()
  private var root:UInt64=0,previous:UInt64=0,epoch:UInt64=0
  private var layout:RegionLayout?
  private static let release=DispatchQueue(label:"remote.region.retire",qos:.userInitiated)
  private func replace(_ fresh:Decoder) {
    let old=decoder
    decoder=fresh
    Self.release.async {old.reset()}
  }
  func reset() {
    root=0;previous=0;epoch=0;layout=nil
    primer.reset()
    replace(Decoder())
  }
  func apply(_ frame:Picture,over anchor:CVPixelBuffer,
             surface:RegionSurface,completion:@escaping(CVPixelBuffer?)->Void) {
    guard let update=RegionVideo.read(frame,reference:anchor) else{completion(nil);return}
    let part=update.picture
    if part.intra {
      epoch=frame.epoch;root=frame.parent;layout=update.layout
    } else if frame.epoch==epoch,root>0,frame.parent>root,frame.parent>previous,
              previous==part.parent,layout?.sameCanvas(update.layout)==true {
      // Only the exterior has a new reference. RegionDecoder has checked
      // its exact epoch and ID. No pixel is copied from an older desktop.
      root=frame.parent
    } else if frame.epoch != epoch || frame.parent != root || previous != part.parent ||
                layout?.sameCanvas(update.layout) != true {
      // A key transported across earlier desktop updates must already
      // have produced a real decoded image of this exact canvas.
      guard part.parent<frame.parent,
            let ready=primer.claim(part,layout:update.layout) else{completion(nil);return}
      replace(ready)
      epoch=frame.epoch;root=frame.parent;layout=update.layout;previous=part.parent
    }
    if !part.disposable {previous=frame.id}
    decoder.decode(part) { crop in
      guard let crop,RegionPlanes.compatible(crop,update.layout.width,update.layout.height),
            let target=surface.materialize(update.changes,over:anchor),
            update.layout.write(from:crop,into:target,packing:false) else{completion(nil);return}
      completion(target)
    }
  }
}

// This encoder never receives the entire source and never owns the
// desktop reference chain. Allocate and prepare it off the input thread.
final class RegionVideoEncoder {
  let width,height:Int
  private let encoder:Encoder
  private let pool:CVPixelBufferPool
  init?(_ layout:RegionLayout,limit:Int) {
    width=layout.width;height=layout.height
    let rate=Self.rate(layout,limit:limit)
    guard let device=try? Encoder(.hevc,width,height,rate,fps:60,datagrams:true) else{return nil}
    encoder=device
    let attrs:[CFString:Any]=[kCVPixelBufferWidthKey:width,kCVPixelBufferHeightKey:height,
      kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:] as NSDictionary]
    var p:CVPixelBufferPool?
    guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&p)==0,let p else{return nil}
    pool=p
  }
  private static func rate(_ layout:RegionLayout,limit:Int)->Int {
    min(26_000_000,max(750_000,min(480*limit,8*layout.width*layout.height+1_200_000)))
  }
  func matches(_ layout:RegionLayout)->Bool {width==layout.width && height==layout.height}
  struct Result {
    let output:Picture?
    let key,reference:Bool
    let bytes:Int
  }
  private func pack(_ frame:CVPixelBuffer,_ layout:RegionLayout)->CVPixelBuffer? {
    var output:CVPixelBuffer?
    let opts=[kCVPixelBufferPoolAllocationThresholdKey:4] as CFDictionary
    guard matches(layout),
          CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,opts,&output)==0,
          let output,layout.write(from:frame,into:output,packing:true) else{return nil}
    return output
  }
  func prime(_ frame:CVPixelBuffer,layout:RegionLayout,epoch:UInt64,id:UInt64,
             limit:Int,constrained:Bool,completion:@escaping(RegionSeed?)->Void) {
    guard let captured=pack(frame,layout) else{completion(nil);return}
    let qp=constrained ? 34 : width*height>=2_600_000 ? 31:27
    encoder.submit(captured,epoch:epoch,id:id,key:true,rate:Self.rate(layout,limit:limit),
                   lean:constrained,stillQP:qp) {unit in completion(unit.flatMap(RegionSeed.init))}
  }
  func submit(_ frame:CVPixelBuffer,aperture:RegionSource.Aperture,epoch:UInt64,id:UInt64,
              parent:UInt64,previous:UInt64,limit:Int,constrained:Bool,
              completion:@escaping(Result?)->Void) {
    let layout=aperture.layout
    guard let output=pack(frame,layout) else{completion(nil);return}
    let w=CVPixelBufferGetWidth(frame),h=CVPixelBufferGetHeight(frame)
    let rate=Self.rate(layout,limit:limit)
    let first=previous==0
    let qp=constrained ? 34 : width*height>=2_600_000 ? 30:26
    encoder.submit(output,epoch:epoch,id:id,key:first,rate:rate,
                   lean:constrained,stillQP:first ? qp:nil) { unit in
      guard var unit,!first || unit.intra else{completion(nil);return}
      unit.parent=unit.intra ? 0:previous
      let bound=unit.intra ? min(RegionFrame.maxPacket,max(8_192,limit*(constrained ? 3:6))) :
        min(RegionFrame.maxPacket,max(4_096,limit*(constrained ? 2:4)))
      let body=RegionVideo.payload(unit,layout:layout,width:w,height:h,
                                   patch:aperture.patch,limit:bound)
      let out=body.flatMap{ Picture(region:$0,epoch:epoch,id:id,parent:parent) }
      completion(Result(output:out,key:unit.intra,reference:!unit.disposable,bytes:unit.payload.count))
    }
  }
}
