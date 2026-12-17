import CoreVideo
import Foundation

// Only compare actual decoded areas. Input provides a search interval,
// never a reason to keep an old viewport visible on its own.
extension ScrollProjection.Layer {
  func ahead(of frame:CVPixelBuffer,applied:Int)->Bool {
    let src=content.image,ox=content.x,oy=content.y
    let w=CVPixelBufferGetWidth(src),h=CVPixelBufferGetHeight(src)
    let guess=(base-factor*applied-top)*sign
    guard w>=240,h>=176,ox>=0,oy>=0,ox+w<=width,oy+h<=height,
          CVPixelBufferGetWidth(frame)==width,CVPixelBufferGetHeight(frame)==height,
          CVPixelBufferGetPixelFormatType(frame)==CVPixelBufferGetPixelFormatType(src),
          CVPixelBufferGetPlaneCount(frame)==2,CVPixelBufferGetPlaneCount(src)==2,
          guess >= -32,guess<min(530,h/2),abs(displacement)>3,
          CVPixelBufferLockBaseAddress(src,.readOnly)==0 else{return false}
    defer {CVPixelBufferUnlockBaseAddress(src,.readOnly)}
    guard CVPixelBufferLockBaseAddress(frame,.readOnly)==0 else{return false}
    defer {CVPixelBufferUnlockBaseAddress(frame,.readOnly)}
    guard let a=RegionPlanes(src),let b=RegionPlanes(frame) else{return false}
    let ay=a.y.assumingMemoryBound(to:UInt8.self),by=b.y.assumingMemoryBound(to:UInt8.self)
    let ac=a.uv.assumingMemoryBound(to:UInt8.self),bc=b.uv.assumingMemoryBound(to:UInt8.self)
    // A receipt can precede the app's repaint by multiple wheel events.
    // Search the whole previously proven shift as well as the receipt.
    // Include zero as a competitor so a caught-up frame always wins a tie.
    let low=0,high=min(h/2,460,max(abs(displacement)+10,guess+32))
    guard low<=high else{return false}
    // Locate the original image in the overlapping decoded lines. Vote
    // on vertical edges. A flat page or repeated pattern cannot win.
    let xStep=max(6,w/32),yStep=max(4,h/28)
    var best=0,next=0,at=0
    for distance in stride(from:low,through:high,by:2) {
      let delta=distance*sign,begin=max(0,-delta),end=min(h,h-delta)
      var good=0,bad=0
      for y in stride(from:begin+3,to:end-3,by:yStep) {
        let l=ay+(y+delta)*a.ys,r=by+(y+oy)*b.ys+ox
        for x in stride(from:4+y%4,to:w-4,by:xStep) {
          let v=Int(l[x])
          if abs(v-Int(l[x+a.ys*2]))>24 || abs(v-Int(l[x-a.ys*2]))>24 {
            if abs(v-Int(r[x]))<17 {good+=1} else {bad+=1}
          }
        }
      }
      let score=good-bad
      if score>best {next=best;best=score;at=delta}
      else {next=max(next,score)}
    }
    guard at != 0,best>=16,best>=next+max(5,best/7) else{return false}
    let start=max(0,-at),end=min(h,h-at)
    var n=0,bad=0,affected=0,bands=0
    for y in stride(from:start,to:end,by:max(4,(h/72)&(~1))) {
      let l=ay+(y+at)*a.ys,r=by+(oy+y)*b.ys+ox
      let old=ac+((y+at)/2)*a.cs,new=bc+((oy+y)/2)*b.cs+ox
      let same=ay+y*a.ys
      var wrong=0
      for x in stride(from:y%8,to:w-1,by:max(6,w/92)) {
        let i=x & ~1
        let v=Int(r[x])
        let err=abs(v-Int(l[x]))
        if err>28 || abs(Int(old[i])-Int(new[i]))>24 ||
           abs(Int(old[i+1])-Int(new[i+1]))>24 {
          wrong+=1;bad+=1
        } else if err<12 && abs(v-Int(same[x]))>30 {
          affected+=1;bands |= 1 << ((y-start)*8/(end-start))
        }
        n+=1
      }
      if wrong>8 {return false}
    }
    return n>=768 && bad*50<n && affected>=50 && bands.nonzeroBitCount>=4
  }
}
