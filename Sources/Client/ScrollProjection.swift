import CoreVideo
import Foundation

// This worker has no input or transport authority. Learn the mapping from
// acknowledged wheel deltas to measured translations of the specific pane.
// A given app can filter or accelerate wheel events, so matching the active
// display scale alone is insufficient.
final class ScrollProjection {
  struct Receipt {
    let epoch:UInt64,id:UInt64
    let at:Double,observed:Double
    let sign:Int,top:Int,displacement:Int
  }
  struct Layer {
    let content:DesktopGPU.Section
    let bank:UInt64
    let width:Int,height:Int
    let epoch:UInt64,id:UInt64
    let at:Double,observed:Double
    let sign:Int,top:Int,displacement:Int
    let factor:Int,base:Int
    var receipt:Receipt {
      Receipt(epoch:epoch,id:id,at:at,observed:observed,sign:sign,top:top,displacement:displacement)
    }
  }
  private struct Anchor {
    let scale:Int,offset:Int
  }
  // A PDF page may be refined once as text comes into view. A failed
  // check stops projection immediately. Keep one read-only interval
  // briefly, so the refined page can be recognized on the return trip.
  private struct Archive {
    let bank:ScrollRows,anchor:Anchor,until:Double
    var first:Int?
  }
  private var archive:Archive?
  private var restored=0
  private var history=[(input:Int,origin:Int)]()
  private var evidence=ScrollBox.Evidence()
  private var rows:ScrollRows?
  private var bank:UInt64=0
  struct Position {
    let bank:UInt64,top:Int,direction:Int
  }
  var position:Position? {
    guard let rows,rows.box.column,rows.compared>=2048,rows.mismatch<0.004,
          anchor != nil,reason==0,leadCount==0,streak>=2 else{return nil}
    return Position(bank:bank,top:rows.origin,direction:direction)
  }
  private var anchor:Anchor?
  private var width=0,height=0
  private var direction=0,streak=0
  private var epoch:UInt64=0,id:UInt64=0
  private var validAt = -Double.infinity,shiftAt = -Double.infinity
  private var lastTop:Int?
  private var current:DesktopGPU.Section?
  private var renderCount=0,reused=0,starved=0,leadCount=0
  private var decision=0
  var renderStats:String {"\(decision),\(renderCount),\(reused),\(starved),\(restored)"}
  private var lastObservation = -Double.infinity
  private var locked=false
  private(set) var reason=0
  private(set) var failures=0
  private var sample=ScrollRows.Comparison()
  private var trimmed=0
  private var blockedUntil = -Double.infinity
  private var successiveMisses=0
  var differences:String {
    "\(sample.worst),\(sample.line),\(sample.luma),\(sample.chroma),\(sample.n),\(trimmed),\(sample.onEdges),\(sample.bands.nonzeroBitCount),\(sample.detailUpdate ? 1:0),\(rows?.usableLower ?? 0),\(rows?.usableUpper ?? 0),\(rows?.blocked ?? 0),\(rows?.reopened ?? 0),\(rows?.box.column == true ? 1:0)"
  }
  var stats:String {
    guard let rows else {return "0,0,0,0,0,0,0,0,0,0,0,0,\(failures)"}
    let q=rows.box
    return "\(q.x),\(q.y),\(q.w),\(q.h),\(rows.origin),\(rows.lower),\(rows.upper),\(anchor?.scale ?? 0),\(anchor?.offset ?? 0),\(streak),\(rows.compared),\(rows.mismatch),\(failures)"
  }

  private func clear(geometry:Bool) {
    rows=nil;anchor=nil;history.removeAll(keepingCapacity:true)
    direction=0;streak=0;lastTop=nil;locked=false;current=nil
    validAt = -.infinity;shiftAt = -.infinity;leadCount=0
    if geometry {
      evidence=ScrollBox.Evidence();archive=nil
      blockedUntil = -.infinity;successiveMisses=0
    }
  }
  func reset() {
    clear(geometry:true)
    width=0;height=0;epoch=0;id=0
    decision=0
    lastObservation = -.infinity
  }
  // A compositor can paint the receipt for a previous wheel update.
  // Use a long, monotone run to identify the scale in this case. A
  // candidate must explain both the total travel and most individual
  // observations, and have repeated near-synchronous confirmations.
  private func delayedColumnAnchor() -> Anchor? {
    guard rows?.box.column==true,history.count>=10,direction != 0,
          let first=history.first,let last=history.last else{return nil}
    let distance=(first.origin-last.origin)*direction
    guard distance>=120,(last.input-first.input)*direction>=48 else{return nil}
    for i in 1..<history.count {
      let a=history[i-1],b=history[i]
      guard (a.origin-b.origin)*direction>0,(b.input-a.input)*direction>=0 else{return nil}
    }
    let budget=min(36,max(12,distance/8))
    var candidate:Anchor?
    for scale in 1...4 {
      let positions=history.map{($0.origin+$0.input*scale)*direction}.sorted()
      let start=positions[positions.count/10]
      let end=positions[positions.count-1-positions.count/10]
      guard end-start<=budget,
            positions.filter({abs($0-start)<=2}).count>=3,
            abs(distance-scale*(last.input-first.input)*direction)<=budget else{continue}
      guard candidate==nil else{return nil}
      candidate=Anchor(scale:scale,offset:start*direction)
    }
    return candidate
  }
  private func calibrate(_ applied:Int,_ position:Int) {
    history.append((applied,position))
    if history.count>20 {history.removeFirst()}
    guard history.count>=6 else{return}
    var high=0,second=0,best:Anchor?
    for factor in 1...4 {
      let votes=history.map{$0.origin+factor*$0.input}.sorted()
      var i=0,winner=0,offset=0
      for j in votes.indices {
        while votes[j]-votes[i]>2 {i+=1}
        if j-i+1>winner {winner=j-i+1;offset=votes[i+winner/2]}
      }
      guard winner>=4 else{continue}
      let support=history.filter{abs($0.origin+factor*$0.input-offset)<=2}
      let low=support.map(\.origin).min() ?? 0,upper=support.map(\.origin).max() ?? 0
      guard upper-low>=24 else{continue}
      if winner>high {second=high;high=winner;best=Anchor(scale:factor,offset:offset)}
      else {second=max(second,winner)}
    }
    if let best, high>=6,high*5>=history.count*3,high>second+1 {
      if let anchor,anchor.scale==best.scale,abs(best.offset-anchor.offset)<=2 {return}
      anchor=best
    } else if anchor==nil {
      anchor=delayedColumnAnchor()
    } else if high*2<history.count && history.count>=12 {
      // A receipt acknowledges delivery to the app, not a repaint. Once an
      // exact scale and origin have been measured, check the optical origin
      // against the interval between successive receipts. This can keep an
      // existing mapping through a one-refresh scheduling shift. It cannot
      // establish a new mapping or move its origin.
      guard let a=anchor else{return}
      var agree=0,checked=0
      for i in 1..<history.count {
        let v=history[i],p=history[i-1]
        let x=a.offset-a.scale*v.input,y=a.offset-a.scale*p.input
        guard abs(x-y)<=min(156,(rows?.box.h ?? 0)/3) else {continue}
        checked+=1
        if min(x,y)-2<=v.origin && v.origin<=max(x,y)+2 {agree+=1}
      }
      if checked<8 || agree*4<checked*3 {anchor=nil}
    }
  }
  private func reconnect(_ frame:CVPixelBuffer,_ match:ScrollField.Match?,
                         _ point:CGPoint,_ applied:Int,_ t:Double)->Bool {
    guard var old=archive else{return false}
    guard t<=old.until else{archive=nil;return false}
    let box=old.bank.box
    let location=CGPoint(x:point.x*CGFloat(width),y:point.y*CGFloat(height))
    guard box.rect.insetBy(dx:12,dy:12).contains(location) else {archive=nil;return false}
    guard !locked,let m=match,m.precise,abs(m.shift)>=4,m.shift%2==0,
          abs(m.shift)*2<box.h,m.matches>240,m.fixed<0.021,m.error<3,
          m.box.intersection(box.rect).width>CGFloat(box.w)*0.82,
          m.box.intersection(box.rect).height>CGFloat(box.h)*0.76 else {
      archive?.first=nil;return false
    }
    let estimate=(old.anchor.offset-applied*old.anchor.scale) & ~1
    guard let first=old.first else {
      guard let top=old.bank.locate(frame,near:estimate) else{return false}
      old.first=top;archive=old;return false
    }
    let top=first-m.shift
    guard abs(top-estimate)<=min(68,box.h/8),old.bank.recognizes(frame,at:top) else {
      archive?.first=nil;return false
    }
    // The second real direction and the absolute document position
    // must both agree, on luma and chroma, before the bank is reusable.
    guard old.bank.relocate(frame,at:top) else{archive=nil;return false}
    bank &+= 1
    archive=nil;rows=old.bank;anchor=old.anchor
    history.removeAll(keepingCapacity:true)
    direction=m.shift<0 ? -1:1;streak=1;locked=false
    current=nil;lastTop=nil;leadCount=0;restored+=1
    return true
  }
  func observe(_ frame:CVPixelBuffer,_ e:UInt64,_ number:UInt64,match:ScrollField.Match?,
               point:CGPoint,applied:Int,when t:Double) {
    let w=CVPixelBufferGetWidth(frame),h=CVPixelBufferGetHeight(frame)
    if width != w || height != h || epoch != e || number<=id {
      clear(geometry:true);width=w;height=h;epoch=e
    }
    if t-lastObservation>0.34 {
      direction=0;streak=0;locked=false;lastTop=nil
    }
    lastObservation=t
    id=number
    sample=ScrollRows.Comparison()
    let shift=match?.shift ?? 0
    let restoredNow=reconnect(frame,match,point,applied,t)
    if let rows,!restoredNow {
      let p=CGPoint(x:point.x*CGFloat(w),y:point.y*CGFloat(h))
      guard rows.box.rect.insetBy(dx:8,dy:8).contains(p) else {
        clear(geometry:true);reason=2;return
      }
      if let match {
        let a=rows.box.rect,b=match.box
        let c=a.intersection(b)
        if rows.box.column && match.matches>=512 && match.error<2.65 &&
            (b.minX<a.minX-10 || b.maxX>a.maxX+10) {
          // An extra-wide paragraph must never scroll in two pieces.
          clear(geometry:false)
          _=evidence.add(match,width:w,height:h,focus:point)
          reason=3;return
        }
        guard shift%2==0,abs(shift)*2<rows.box.h,!c.isEmpty,
              c.width>=min(a.width,b.width)*0.78,c.height>=min(a.height,b.height)*0.70 else {
          clear(geometry:true);reason=3;return
        }
      }
      let calibrated=anchor.map {
        streak>=6 && abs(rows.origin-shift+applied*$0.scale-$0.offset)<=32 &&
          (match==nil || (match?.precise==true && (match?.fixed ?? 1)<0.012 && (match?.error ?? 10)<1.5))
      } ?? false
      let valid=rows.observe(frame,shift:shift,calibrated:calibrated)
      sample=rows.comparison
      if sample.trimmed {trimmed+=1}
      if sample.trimmed || sample.detailUpdate {current=nil}
      if !valid {
        if let match {evidence.boundary(sample,in:rows.box,moving:match)}
        // On a burst the actual page can advance beyond the sparse
        // matcher's search radius. Use input only to locate a candidate.
        // A candidate must agree with both original planes independently.
        guard match==nil,let a=anchor,
              rows.recover(frame,near:rows.origin+applied*a.scale-a.offset) else {
          if let a=anchor,streak>=2,rows.usableUpper-rows.usableLower>rows.box.h+128,
             archive==nil || (archive?.until ?? 0)<t {
            archive=Archive(bank:rows,anchor:a,until:t+3.0)
          }
          // Independent video, a changing background or a fixed control
          // can invalidate the same proposal repeatedly. Give decoding
          // priority over rebuilding a cache that never survives a shift.
          if rows.box.column && streak<2 {
            successiveMisses+=1
            if successiveMisses>=3 {blockedUntil=t+0.105;successiveMisses=0}
          }
          failures+=1;clear(geometry:false);reason=4;return
        }
        locked=false;lastTop=nil;current=nil
      }
    } else if !restoredNow {
      guard let match,let box=evidence.add(match,width:w,height:h,focus:point),t>=blockedUntil,
            let fresh=ScrollRows(box,frame:frame) else {reason=1;return}
      bank &+= 1
      rows=fresh
    }
    guard let rows else{return}
    validAt=t
    if let match,shift != 0 {
      let sgn=shift<0 ? -1:1
      if direction != sgn {
        streak=0;locked=false;lastTop=nil
        if rows.box.column {history.removeAll(keepingCapacity:true)}
      }
      direction=sgn
      // A fixed margin outside the learned viewport can make the coarse
      // classifier waver for one tick. A locked projection may continue
      // only if independent Y and UV checks disagree at most once.
      let clean=locked && rows.compared>=2048 && rows.mismatch*Double(rows.compared)<1.5 &&
        match.matches>=512 && match.missed*60<=match.matches
      let verifiedColumn=rows.box.column && rows.compared>=2048 && rows.mismatch<0.004 &&
        match.support>=28 && match.support>match.second*3 && match.matches>=512 &&
        match.missed*12<match.matches && match.fixed<0.14 && match.error<2.65
      if (match.precise && (match.fixed<0.025 || clean) && match.error<=4) || verifiedColumn {
        streak+=1;shiftAt=t
        if streak>=2 {successiveMisses=0}
        calibrate(applied,rows.origin)
      } else {
        streak=max(0,streak-1)
        locked=false;lastTop=nil
      }
    }
    if let a=anchor,abs(rows.origin+applied*a.scale-a.offset)>min(156,rows.box.h/3) {
      // Event acceptance can precede the actual application repaint.
      // Do not advance or erase an optically valid page on the first
      // early receipt. Recalibrate if the disagreement persists.
      leadCount+=1
      if leadCount>=3 {anchor=nil;history.removeAll(keepingCapacity:true);locked=false;lastTop=nil}
      reason=5;return
    } else {leadCount=0}
    reason=0
  }
  func project(total:Int,sign:Int,at t:Double)->Layer? {
    defer {decision=reason}
    guard leadCount==0 else {reason=5;return nil}
    guard let rows else {return nil}
    guard let a=anchor,direction==sign,streak>=3 else {
      reason=6;locked=false;lastTop=nil;return nil
    }
    guard t-validAt<0.170,t-shiftAt<0.185 else {
      reason=7;locked=false;lastTop=nil;return nil
    }
    // Both planes share an even edge. Quantize the requested *absolute*
    // position, never the delta, so rounding cannot accumulate over time.
    let requested=(a.offset-total*a.scale) & ~1
    // Approach the boundary of confirmed rows, then let the source catch
    // up. An uncovered row must never expose an older position for a tick.
    let edge=sign>0 ? rows.usableLower : rows.usableUpper-rows.box.h
    let target=sign>0 ? max(requested,edge) : min(requested,edge)
    let shift=rows.origin-target
    if rows.box.column && abs(shift)>min(132,rows.box.h/6) {
      reason=8;locked=false;lastTop=nil;return nil
    }
    guard shift*sign>=2,abs(shift)<=min(460,rows.box.h/2) else {
      reason=8;locked=false;lastTop=nil;return nil
    }
    guard rows.contains(target) else {
      reason=9;locked=false;lastTop=nil;return nil
    }
    if locked,let lastTop,(lastTop-target)*sign<0 {
      reason=10;locked=false;self.lastTop=nil;return nil
    }
    let section:DesktopGPU.Section
    if locked,lastTop==target,let cached=current {
      section=cached;reused+=1
    } else if let image=rows.copySection(at:target) {
      section=image;current=image;renderCount+=1
    } else {
      starved+=1;reason=11;return nil
    }
    locked=true
    lastTop=target
    reason=12
    return Layer(content:section,bank:bank,width:width,height:height,epoch:epoch,id:id,at:t,
                 observed:validAt,sign:sign,top:target,displacement:shift,
                 factor:a.scale,base:a.offset)
  }
}
