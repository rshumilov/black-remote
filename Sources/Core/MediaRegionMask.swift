import Foundation

// Sparse edits relative to the immutable, uncompressed capture of the
// desktop anchor. The values on the wire are ABSOLUTE new samples. The
// peer's independently decoded HEVC image is never an XOR predictor.
enum RegionMask {
  static let maximum=192*1024
  static func encode(_ data:Data,over base:Data)->Data? {
    let count=data.count,header=(count+7)>>3
    guard count>=128,count<=maximum,count==base.count else{return nil}
    var result=Data(count:header+count)
    let end=result.withUnsafeMutableBytes { (out:UnsafeMutableRawBufferPointer)->Int in
      data.withUnsafeBytes { (now:UnsafeRawBufferPointer)->Int in
        base.withUnsafeBytes { (before:UnsafeRawBufferPointer)->Int in
          var dst=header,i=0
          while i<count {
            let span=min(8,count-i)
            if span==8,now.loadUnaligned(fromByteOffset:i,as:UInt64.self)
                == before.loadUnaligned(fromByteOffset:i,as:UInt64.self) {
              i+=8;continue
            }
            var tag:UInt8=0
            for k in 0..<span where now[i+k] != before[i+k] {
              tag |= UInt8(1<<k)
              out[dst]=now[i+k]
              dst+=1
            }
            out[i>>3]=tag;i+=span
          }
          return dst
        }
      }
    }
    guard end>header,end+4<count else{return nil}
    result.count=end
    return result
  }
  static func valid(_ data:Data,count:Int)->Bool {
    let n=(count+7)>>3
    guard count>=128,count<=maximum,n<data.count,data.count+4<count else{return false}
    return data.withUnsafeBytes { (p:UnsafeRawBufferPointer)->Bool in
      if count&7 != 0 && p[n-1]>>(count&7) != 0 {return false}
      var bytes=n
      for i in 0..<n {bytes+=p[i].nonzeroBitCount}
      return bytes==p.count
    }
  }
  // Geometry, bit count, last-byte padding and literal count have all
  // been validated before allocating or modifying the output surface.
  static func apply(_ data:Data,count:Int,areas:[PixelArea],
                    y:UnsafeMutableRawPointer,ys:Int,uv:UnsafeMutableRawPointer,cs:Int) {
    data.withUnsafeBytes { (block:UnsafeRawBufferPointer) in
      let values=block.baseAddress!.assumingMemoryBound(to:UInt8.self)
      var index=0,cursor=(count+7)>>3
      for a in areas {
        for plane in 0...1 {
          let base=(plane==0 ? y:uv).assumingMemoryBound(to:UInt8.self)
          let pitch=plane==0 ? ys:cs
          for row in (a.y>>plane)..<(a.endY>>plane) {
            let dst=base+row*pitch+a.x
            var x=0
            while x<a.w {
              let bit=index&7,span=min(8-bit,a.w-x)
              var flags=(Int(values[index>>3])>>bit)&((1<<span)-1)
              if flags==255 {
                memcpy(dst+x,values+cursor,8)
                cursor+=8
              } else {
                while flags != 0 {
                  dst[x+flags.trailingZeroBitCount]=values[cursor]
                  flags &= flags-1
                  cursor+=1
                }
              }
              x+=span;index+=span
            }
          }
        }
      }
    }
  }
}
