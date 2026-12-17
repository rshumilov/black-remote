import Foundation
import CoreVideo

// The original luminance plane is the only input. A sparse grid of stroke
// widths and contrast changes distinguishes new sharp content from a
// mostly static background. It never certifies a pixel for reconstruction.
final class ScreenDetail {
  struct Sample {
    var changed=0,strokes=0,changedStrokes=0,count=0
    var newType:Bool {
      count>0 && strokes*140>count && changedStrokes>=max(4,count/7000)
    }
    var broad:Bool {count>0 && changed*10>count}
  }

  // One pending scan per session. All access to the grid is confined to
  // the analysis queue. Never wait for GPU ownership on the input thread.
  private final class Scanner {
    private var prior=[UInt16]()
    private var width=0,height=0
    func measure(_ frame:CVPixelBuffer) -> Sample {
      let w=CVPixelBufferGetWidth(frame),h=CVPixelBufferGetHeight(frame)
      guard w>=320,h>=200,RegionPlanes.compatible(frame,w,h),
            CVPixelBufferLockBaseAddress(frame,.readOnly)==0 else{return Sample()}
      defer {CVPixelBufferUnlockBaseAddress(frame,.readOnly)}
      guard let planes=RegionPlanes(frame) else{return Sample()}
      let step=12
      let cold=w != width || h != height
      if cold {
        width=w;height=h
        prior=Array(repeating:0,count:(w/step)*(h/step))
      }
      var result=Sample()
      let rows=h/step,cols=w/step
      prior.withUnsafeMutableBufferPointer { grid in
        for j in 0..<rows {
          var p=(planes.y+(j*step+4)*planes.ys+(j%5)*2).assumingMemoryBound(to:UInt8.self)
          for i in 0..<cols {
            let a=Int(p[0]),b=Int(p[2]),c=Int(p[planes.ys*2])
            let edge=max(abs(b-a),abs(c-a))
            let index=j*cols+i
            let old=Int(grid[index])
            grid[index]=UInt16(a | edge<<8)
            let different=abs(a-(old & 255))>9 || abs(edge-(old>>8))>11
            if different {result.changed+=1}
            if edge>=44 {
              result.strokes+=1
              if different {result.changedStrokes+=1}
            }
            p+=step
          }
        }
      }
      if cold {return Sample()}
      result.count=rows*cols
      return result
    }
  }
  private let queue=DispatchQueue(label:"BlackRemote.contrast",qos:.userInitiated)
  private let scanner=Scanner()
  private var scanning=false
  private var lastSample = -Double.infinity
  private var sharpUntil=0.0
  private var lastSkip = -Double.infinity
  private var spent=0.0,updated=0.0
  private var lastRegion = -Double.infinity

  func inspect(_ source:CVPixelBuffer,at t:Double,record:@escaping(Sample,Double)->Void) {
    guard !scanning,t-lastSample>=0.024 else{return}
    scanning=true
    lastSample=t
    queue.async { [scanner,weak self] in
      let began=now()
      let marks=scanner.measure(source)
      let cost=now()-began
      DispatchQueue.main.async { [weak self] in
        guard let self else{return}
        self.scanning=false
        if marks.newType {
          self.sharpUntil=max(self.sharpUntil,t+(marks.broad ? 0.36:0.19))
        }
        record(marks,cost)
      }
    }
  }
  func charge(_ bytes:Int,region:Bool,at time:Double) {
    if region {lastRegion=time}
    if time>updated {spent*=exp(-min(15,(time-updated)/0.22))}
    updated=time
    spent+=Double(bytes)
  }
  func budget(_ usual:Int,target:Int,capacity:Double,pixels:Int,at time:Double)->Int {
    // After a regional stream the full encoder still references the last
    // desktop. A large difference on that transition is normal.
    guard time<sharpUntil || time-lastRegion<0.24,capacity>0,usual<target else{return usual}
    let measured=spent*exp(-min(15,max(0,time-updated)/0.22))*8/0.22
    guard measured<capacity*0.55 else{return usual}
    return max(usual,min(target,Int(capacity*0.67),pixels*7))
  }

  // Only a non-reference temporal sample may be omitted, and only with
  // another real capture ready. No retries or clock-driven replacements.
  func redundant(_ frame:Picture,at time:Double,rate:Int)->Bool {
    guard time-lastSkip>0.32,frame.disposable,!frame.intra,!frame.isRegion,
          !frame.recovery,frame.referenceToken==nil,frame.regionSeed==nil,
          frame.payload.count>max(96_000,rate/320) else{return false}
    lastSkip=time
    return true
  }
}
