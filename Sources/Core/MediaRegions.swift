import Compression
import CoreVideo
import Foundation

// All coordinates are in input pixels, top left origin. Even edges keep a
// chroma pair with its luma pixels. Never address padding in an IOSurface.
struct PixelArea: Equatable {
  let x, y, w, h: Int
  init(_ x: Int, _ y: Int, _ w: Int, _ h: Int) {
    self.x = x; self.y = y; self.w = w; self.h = h
  }
  static let zero = PixelArea(0,0,0,0)
  var endX: Int { x+w }
  var endY: Int { y+h }
  var bytes: Int { w*h*3/2 }
  func fits(_ width: Int, _ height: Int) -> Bool {
    min(x,y) >= 0 && w > 0 && h > 0 && w <= width && h <= height &&
      x <= width-w && y <= height-h && (x|y|w|h)&1 == 0
  }
  func intersects(_ other: PixelArea) -> Bool {
    endX > other.x && other.endX > x && endY > other.y && other.endY > y
  }
}

struct PixelShift: Equatable {
  let area: PixelArea, dx, dy: Int
  static let none = PixelShift(area:.zero,dx:0,dy:0)
  func fits(_ width: Int, _ height: Int) -> Bool {
    if dx == 0 && dy == 0 { return area == .zero }
    return area.fits(width,height) &&
      dx >= area.endX-width && dy >= area.endY-height && dx <= area.x && dy <= area.y &&
      (dx|dy)&1 == 0
  }
}

// Payload of a disposable picture. Epoch and parent ID are authenticated as
// part of the outer Picture. A region update is never a codec reference.
struct RegionFrame {
  static let version: UInt8 = 5
  static let maxBytes = 512 * 1024, maxPacket = 96 * 1024, maxAreas = 192
  private static let signature: UInt32 = 0x42524431  // BRD1
  let width, height: Int
  let shift: PixelShift
  let areas: [PixelArea]
  let pixels: Data
  var selective=false
  // Only used on the sender during comparison. Not a transmitted field.
  var basis:Data?
  func sparse()->RegionFrame? {
    guard !selective,shift == .none,let basis,
          let body=RegionMask.encode(pixels,over:basis) else{return nil}
    return RegionFrame(width:width,height:height,shift:shift,areas:areas,pixels:body,selective:true)
  }
  func validatedSize()->Int? {
    guard let size=Self.rawCount(width,height,shift,areas) else{return nil}
    if selective {
      guard shift == .none,RegionMask.valid(pixels,count:size) else{return nil}
    } else if size != pixels.count {return nil}
    return size
  }

  enum Packing: UInt8 {
    case raw, lz4, lzfse
    var algorithm: compression_algorithm { self == .lzfse ? COMPRESSION_LZFSE : COMPRESSION_LZ4 }
  }
  static func validSize(_ w: Int, _ h: Int) -> Bool {
    (2...4096).contains(w) && (2...4096).contains(h) && (w|h)&1 == 0
  }
  static func rawCount(_ w: Int, _ h: Int, _ move: PixelShift, _ areas: [PixelArea]) -> Int? {
    guard validSize(w,h), move.fits(w,h), areas.count <= maxAreas,
          !areas.isEmpty || move != .none else { return nil }
    var bytes=0
    for (i,r) in areas.enumerated() {
      guard r.fits(w,h), r.bytes <= maxBytes-bytes else { return nil }
      for j in 0..<i where r.intersects(areas[j]) { return nil }
      bytes += r.bytes
    }
    return bytes
  }
  func packed(_ format: Packing, limit: Int = Self.maxPacket) -> Data? {
    guard validatedSize() != nil else { return nil }
    let cap = min(limit,Self.maxPacket)
    let header = 24+8*areas.count+(selective ? 4:0)
    guard cap >= header else { return nil }
    var coding=Packing.raw, block=pixels
    if !pixels.isEmpty && format != .raw && cap > header {
      var buffer = Data(count:min(cap-header,pixels.count))
      let length=buffer.withUnsafeMutableBytes { (dst:UnsafeMutableRawBufferPointer) in
        pixels.withUnsafeBytes { (src:UnsafeRawBufferPointer) in
          compression_encode_buffer(dst.baseAddress!.assumingMemoryBound(to:UInt8.self),dst.count,
            src.baseAddress!.assumingMemoryBound(to:UInt8.self),src.count,nil,format.algorithm)
        }
      }
      if length > 0 && length < pixels.count {
        coding=format
        buffer.count=length
        block=buffer
      }
    }
    guard block.count <= cap-header else { return nil }
    var data=Data(capacity:header+block.count)
    func write(_ r:PixelArea) {
      data.put(UInt16(r.x)); data.put(UInt16(r.y)); data.put(UInt16(r.w)); data.put(UInt16(r.h))
    }
    data.put(Self.signature)
    data.put(UInt16(width)); data.put(UInt16(height))
    data.put(Int16(shift.dx)); data.put(Int16(shift.dy)); write(shift.area)
    data.put(UInt16(areas.count)); data.append(coding.rawValue); data.append(selective ? 1:0)
    for area in areas { write(area) }
    if selective {data.put(UInt32(pixels.count))}
    data.append(block)
    return data
  }
  static func unpack(_ bytes: Data, width w:Int, height h:Int) -> RegionFrame? {
    guard bytes.count >= 24, bytes.count <= maxPacket,
          bytes.number(0) as UInt32 == signature, validSize(w,h),
          Int(bytes.number(4) as UInt16) == w, Int(bytes.number(6) as UInt16) == h,
          let format=Packing(rawValue:bytes[bytes.startIndex+22]),
          bytes[bytes.startIndex+23] <= 1 else { return nil }
    let selective=bytes[bytes.startIndex+23]==1
    let n=Int(bytes.number(20) as UInt16)
    let offset=24+n*8+(selective ? 4:0)
    guard n <= maxAreas, bytes.count >= offset else { return nil }
    func area(_ i:Int) -> PixelArea {
      PixelArea(Int(bytes.number(i) as UInt16),Int(bytes.number(i+2) as UInt16),
                Int(bytes.number(i+4) as UInt16),Int(bytes.number(i+6) as UInt16))
    }
    let move=PixelShift(area:area(12),dx:Int(bytes.number(8) as Int16),dy:Int(bytes.number(10) as Int16))
    let areas=(0..<n).map { area(24+$0*8) }
    guard let raw=rawCount(w,h,move,areas) else {return nil}
    let size:Int
    if selective {
      size=Int(bytes.number(offset-4) as UInt32)
      guard move == .none,raw>=128,raw<=RegionMask.maximum,
            size>(raw+7)/8,size+4<raw else{return nil}
    } else {size=raw}
    let pixels:Data
    if format == .raw {
      guard bytes.count-offset == size else { return nil }
      pixels=bytes.dropFirst(offset)
    } else {
      // One complete stream. A prefix, trailing bytes or even one extra
      // decompressed byte invalidates the entire update.
      // Compression.framework may consume bytes beyond the first terminator.
      // Require the last four bytes to complete exactly one encoded stream.
      let trailer:UInt32 = format == .lz4 ? 0x62763424 : 0x62767824
      guard size>0, bytes.count>offset+4, bytes.count-offset < size,
            bytes.number(bytes.count-4) as UInt32 == trailer else { return nil }
      var output=Data(count:size+1)
      let valid=output.withUnsafeMutableBytes { (dst:UnsafeMutableRawBufferPointer) -> Bool in
        bytes.withUnsafeBytes { (src:UnsafeRawBufferPointer) -> Bool in
          let out=dst.baseAddress!.assumingMemoryBound(to:UInt8.self)
          let input=src.baseAddress!.advanced(by:offset).assumingMemoryBound(to:UInt8.self)
          var stream=compression_stream(dst_ptr:out,dst_size:dst.count,
                                        src_ptr:input,src_size:src.count-offset,state:nil)
          guard compression_stream_init(&stream,COMPRESSION_STREAM_DECODE,format.algorithm) == COMPRESSION_STATUS_OK else { return false }
          defer { compression_stream_destroy(&stream) }
          stream.dst_ptr=out;stream.dst_size=dst.count
          stream.src_ptr=input;stream.src_size=src.count-offset-4
          guard compression_stream_process(&stream,0)==COMPRESSION_STATUS_OK,
                stream.src_size==0,stream.dst_size>0 else {return false}
          stream.src_ptr=input+(src.count-offset-4);stream.src_size=4
          let result=compression_stream_process(&stream,Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
          return result == COMPRESSION_STATUS_END && stream.src_size==0 && stream.dst_size==1
        }
      }
      guard valid else { return nil }
      output.count=size
      pixels=output
    }
    if selective,!RegionMask.valid(pixels,count:raw) {return nil}
    return RegionFrame(width:w,height:h,shift:move,areas:areas,pixels:pixels,selective:selective)
  }
}

// The pointers live only while the corresponding CVPixelBuffer is locked.
struct RegionPlanes {
  let w,h,ys,cs:Int
  let y,uv:UnsafeRawPointer
  static func compatible(_ source:CVPixelBuffer,_ width:Int,_ height:Int) -> Bool {
    RegionFrame.validSize(width,height) &&
      CVPixelBufferGetPixelFormatType(source)==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
      CVPixelBufferGetWidth(source)==width && CVPixelBufferGetHeight(source)==height &&
      CVPixelBufferGetPlaneCount(source)==2 &&
      CVPixelBufferGetWidthOfPlane(source,0)==width && CVPixelBufferGetHeightOfPlane(source,0)==height &&
      CVPixelBufferGetWidthOfPlane(source,1)==width/2 && CVPixelBufferGetHeightOfPlane(source,1)==height/2 &&
      CVPixelBufferGetBytesPerRowOfPlane(source,0)>=width && CVPixelBufferGetBytesPerRowOfPlane(source,1)>=width
  }
  init?(_ source: CVPixelBuffer) {
    w=CVPixelBufferGetWidth(source);h=CVPixelBufferGetHeight(source)
    guard Self.compatible(source,w,h),let luma=CVPixelBufferGetBaseAddressOfPlane(source,0),
          let chroma=CVPixelBufferGetBaseAddressOfPlane(source,1) else {return nil}
    y=UnsafeRawPointer(luma);uv=UnsafeRawPointer(chroma)
    ys=CVPixelBufferGetBytesPerRowOfPlane(source,0)
    cs=CVPixelBufferGetBytesPerRowOfPlane(source,1)
  }
  func extract(_ areas:[PixelArea]) -> Data? {
    var length=0
    for area in areas {
      guard area.fits(w,h),area.bytes<=RegionFrame.maxBytes-length else {return nil}
      length+=area.bytes
    }
    var out=Data(count:length)
    if length>0 {
      out.withUnsafeMutableBytes { (b:UnsafeMutableRawBufferPointer) in
        var dst=b.baseAddress!
        for r in areas {
          for j in r.y..<r.endY {
            memcpy(dst,y+j*ys+r.x,r.w);dst+=r.w
          }
          for j in r.y/2..<r.endY/2 {
            memcpy(dst,uv+j*cs+r.x,r.w);dst+=r.w
          }
        }
      }
    }
    return out
  }
}

// Called serially on the decode queue. The reference is immutable, including
// when source and destination overlap or a drawable still uses the reference.
final class RegionSurface {
  private var pool:CVPixelBufferPool?, width=0,height=0
  private let poolLock=NSLock()
  func decode(_ bytes:Data, over reference:CVPixelBuffer) -> (CVPixelBuffer,PixelShift)? {
    let w=CVPixelBufferGetWidth(reference), h=CVPixelBufferGetHeight(reference)
    guard let delta=RegionFrame.unpack(bytes,width:w,height:h),
          let target=materialize(delta,over:reference) else{return nil}
    return (target,delta.shift)
  }
  func materialize(_ change:RegionFrame?,over reference:CVPixelBuffer)->CVPixelBuffer? {
    let w=CVPixelBufferGetWidth(reference), h=CVPixelBufferGetHeight(reference)
    guard RegionPlanes.compatible(reference,w,h) else{return nil}
    if let change {
      guard change.width==w,change.height==h,change.validatedSize() != nil else{return nil}
    }
    guard let pool=poolFor(w,h) else{return nil}
    return copy(change,reference,pool,w,h)
  }
  private func poolFor(_ w:Int,_ h:Int)->CVPixelBufferPool? {
    poolLock.lock();defer{poolLock.unlock()}
    if pool==nil || width != w || height != h {
      let attrs:[CFString:Any]=[kCVPixelBufferWidthKey:w,kCVPixelBufferHeightKey:h,
        kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey:true,kCVPixelBufferIOSurfacePropertiesKey:[:] as NSDictionary]
      var next:CVPixelBufferPool?
      guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&next)==0 else {return nil}
      pool=next;width=w;height=h
    }
    return pool
  }
  private func copy(_ change:RegionFrame?,_ reference:CVPixelBuffer,_ pool:CVPixelBufferPool,
                    _ w:Int,_ h:Int)->CVPixelBuffer? {
    var copy:CVPixelBuffer?
    let limits=[kCVPixelBufferPoolAllocationThresholdKey:12] as CFDictionary
    guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,limits,&copy)==0,
          let target=copy,RegionPlanes.compatible(target,w,h),
          CVPixelBufferLockBaseAddress(reference,.readOnly)==0 else {return nil}
    defer { CVPixelBufferUnlockBaseAddress(reference,.readOnly) }
    guard let src=RegionPlanes(reference),CVPixelBufferLockBaseAddress(target,[])==0 else {return nil}
    defer { CVPixelBufferUnlockBaseAddress(target,[]) }
    guard let outY=CVPixelBufferGetBaseAddressOfPlane(target,0),
          let outUV=CVPixelBufferGetBaseAddressOfPlane(target,1) else {return nil}
    let ys=CVPixelBufferGetBytesPerRowOfPlane(target,0)
    let cs=CVPixelBufferGetBytesPerRowOfPlane(target,1)
    let m=change?.shift ?? .none
    // Copy each row once. The two sides use the same position in the parent.
    func plane(_ input:UnsafeRawPointer,_ from:Int,_ output:UnsafeMutableRawPointer,_ to:Int,_ div:Int) {
      let a=m.area
      let top=a.y/div,bottom=a.endY/div
      if from==w && to==w && top>0 {memcpy(output,input,top*w)}
      else {for j in 0..<top {memcpy(output+j*to,input+j*from,w)}}
      for j in top..<bottom {
        let old=input+j*from,new=output+j*to
        if a.x>0 {memcpy(new,old,a.x)}
        memcpy(new+a.x,old-(m.dy/div)*from+(a.x-m.dx),a.w)
        if a.endX<w {memcpy(new+a.endX,old+a.endX,w-a.endX)}
      }
      if from==w && to==w && bottom<h/div {
        memcpy(output+bottom*w,input+bottom*w,(h/div-bottom)*w)
      } else {for j in bottom..<h/div {memcpy(output+j*to,input+j*from,w)}}
    }
    plane(src.y,src.ys,outY,ys,1)
    plane(src.uv,src.cs,outUV,cs,2)
    if let delta=change,delta.selective {
      let length=delta.areas.reduce(0){$0+$1.bytes}
      RegionMask.apply(delta.pixels,count:length,areas:delta.areas,y:outY,ys:ys,uv:outUV,cs:cs)
    } else if let delta=change,!delta.areas.isEmpty {
      delta.pixels.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
        var cursor=bytes.baseAddress!
        for area in delta.areas {
          for j in area.y..<area.endY {
            memcpy(outY+j*ys+area.x,cursor,area.w);cursor+=area.w
          }
          for j in area.y/2..<area.endY/2 {
            memcpy(outUV+j*cs+area.x,cursor,area.w);cursor+=area.w
          }
        }
      }
    }
    CVBufferPropagateAttachments(reference,target)
    return target
  }
}
