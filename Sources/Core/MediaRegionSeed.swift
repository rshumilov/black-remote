import CoreMedia
import CoreVideo
import Foundation

// A real crop key may be larger than an entire refresh budget. Send it
// over several required desktop pictures. It is never a presentation,
// never replaces a desktop reference and never advances user input.
struct RegionSeed {
  static let maximum=208*1024
  let id:UInt64
  let data:Data
  let epoch:UInt64
  var next=0
  init?(_ picture:Picture) {
    guard picture.intra,picture.codec == .hevc,picture.id>0,picture.epoch>0,
          picture.parent==0,!picture.recovery,!picture.disposable,
          !picture.isRegion,picture.regionSeed==nil,
          Picture.validHEVCSetup(picture.params) else{return nil}
    let bytes=picture.data
    guard bytes.count<=Self.maximum else{return nil}
    id=picture.id;epoch=picture.epoch;data=bytes
  }
  mutating func append(to frame:inout Picture,limit:Int)->Int {
    guard !frame.isRegion,!frame.intra,!frame.recovery,!frame.disposable,
          frame.codec == .hevc,frame.id>id,frame.epoch==epoch,
          next<data.count,limit>=2_048 else{return 0}
    let budget=min(16_384,limit*2/3,max(0,limit*2-frame.payload.count-128))
    guard budget>=1024 else{return 0}
    let take=min(budget,data.count-next)
    var block=Data(capacity:16+take)
    block.put(id);block.put(UInt32(next));block.put(UInt32(data.count))
    block.append(data.dropFirst(next).prefix(take))
    frame.regionSeed=block
    next+=take
    return take
  }
}

final class RegionSeedReceiver {
  private final class Slot {
    let id,epoch:UInt64
    let width,height:Int
    let decoder=Decoder()
    init(_ picture:Picture,_ w:Int,_ h:Int) {
      epoch=picture.epoch;id=picture.id;width=w;height=h
    }
  }
  private let lock=NSLock()
  private var pending:Slot?,ready:Slot?
  private var bytes=Data()
  private var total=0
  private var id:UInt64=0,epoch:UInt64=0
  private let queue=DispatchQueue(label:"remote.region.prime",qos:.userInitiated)
  var receipt:UInt64 {
    lock.lock();defer{lock.unlock()}
    return ready?.id ?? 0
  }
  // Only called on the serial video decode queue. Invalidation also
  // invalidates the completion of an already-running hardware request.
  func reset() {
    bytes=Data();id=0;epoch=0;total=0
    lock.lock();ready=nil;pending=nil;lock.unlock()
  }
  func consume(_ item:Picture) {
    guard let fragment=item.regionSeed,fragment.count>16,fragment.count<=32768,
          !item.isRegion,!item.intra,!item.recovery,!item.disposable,
          item.codec == .hevc,item.parent>0 else{return}
    let key:UInt64=fragment.number(0)
    let start=Int(fragment.number(8) as UInt32)
    let length=Int(fragment.number(12) as UInt32)
    guard key>0,key<item.id,length<=RegionSeed.maximum,start<length,
          fragment.count-16<=length-start else{return}
    if start==0 {
      guard epoch != item.epoch || key>id else{return}
      bytes=Data(capacity:length);id=key;epoch=item.epoch;total=length
    }
    guard id==key,epoch==item.epoch,total==length,start==bytes.count else{return}
    bytes.append(fragment.dropFirst(16))
    guard bytes.count==total else{return}
    let unit=bytes
    bytes=Data();total=0
    guard unit.first==Codec.hevc.rawValue,let frame=Picture(unit),frame.intra,
          frame.epoch==epoch,frame.id==id,frame.parent==0,frame.afterInput==0,
          frame.captureTime==0,!frame.isRegion,frame.regionSeed==nil,
          !frame.disposable,!frame.recovery,Picture.validHEVCSetup(frame.params),
          let description=frame.format() else{return}
    let geometry=CMVideoFormatDescriptionGetDimensions(description)
    let w=Int(geometry.width),h=Int(geometry.height)
    guard RegionFrame.validSize(w,h),w>=96,h>=64,w*h<=12_000_000 else{return}
    let slot=Slot(frame,w,h)
    lock.lock();pending=slot;lock.unlock()
    queue.async { [weak self,weak slot] in
      guard let slot,let self else{return}
      slot.decoder.decode(frame) { [weak self,weak slot] buffer in
        guard let self,let slot,let image=buffer,
              RegionPlanes.compatible(image,slot.width,slot.height) else{return}
        self.lock.lock()
        if self.pending===slot {self.ready=slot;self.pending=nil}
        self.lock.unlock()
      }
      slot.decoder.finishSubmittedFrames()
    }
  }
  func claim(_ picture:Picture,layout:RegionLayout)->Decoder? {
    lock.lock();defer{lock.unlock()}
    guard let slot=ready,slot.id==picture.parent,slot.epoch==picture.epoch,
          slot.width==layout.width,slot.height==layout.height else{return nil}
    ready=nil
    return slot.decoder
  }
}
