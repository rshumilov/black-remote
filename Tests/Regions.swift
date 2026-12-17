import Foundation
import CoreVideo

extension Tests {
  static func testRegions() {
    let w=320,h=180
    let scroll=PixelShift(area:PixelArea(16,18,288,132),dx:0,dy:-8)
    let raw=Data(repeating:114,count:288*8*3/2)
    let delta=RegionFrame(width:w,height:h,shift:scroll,areas:[PixelArea(16,150,288,8)],pixels:raw)
    func read(_ d:Data) -> RegionFrame? {RegionFrame.unpack(d,width:w,height:h)}
    for packing in [RegionFrame.Packing.raw,.lz4,.lzfse] {
      let data=delta.packed(packing)!
      var span=Data([0,2,4])
      span.append(data)
      let frame=read(span.dropFirst(3))
      check(frame?.shift==scroll && frame?.areas==delta.areas && frame?.pixels==raw,
            "region \(packing) with nonzero start index")
      var appended=data
      appended.append(contentsOf:data.suffix(4))
      let truncated=(0..<data.count).allSatisfy {read(data.prefix($0))==nil}
      check(truncated && read(appended)==nil && read(data+Data([0]))==nil,
            "region \(packing) rejects truncation, concatenation and trailing data")
      check(RegionFrame.unpack(data,width:w-2,height:h)==nil &&
            RegionFrame.unpack(data,width:w,height:h+2)==nil && delta.packed(packing,limit:12)==nil,
            "region \(packing) validates dimensions and cap")
    }
    let wire=delta.packed(.lz4)!
    func invalid(_ i:Int,_ v:UInt8) -> Bool {
      var data=wire
      data[i]=v
      return read(data)==nil
    }
    check(invalid(0,0) && invalid(23,1) && invalid(22,99) && invalid(21,253) && invalid(20,1),
          "region signature, padding, format and count")
    check(invalid(9,1) && invalid(9,32) && invalid(14,254) && invalid(19,176) &&
          invalid(25,1) && invalid(27,3) && invalid(31,32),
          "region source, clipping and chroma alignment")
    check(RegionFrame.rawCount(w,h,.none,[])==nil && RegionFrame.rawCount(w,h,scroll,[])==0 &&
          RegionFrame.rawCount(w,h,scroll,delta.areas+delta.areas)==nil &&
          RegionFrame.rawCount(4096,4096,.none,[PixelArea(0,0,4096,4096)])==nil &&
          RegionFrame.rawCount(4098,h,.none,delta.areas)==nil &&
          RegionFrame.rawCount(4096,h,.none,(0...192).map{PixelArea(2*$0,0,2,2)})==nil,
          "region empty literal, overlap, memory and tile caps")
    check(!PixelArea(Int.max,0,2,2).fits(120,120) &&
          !PixelShift(area:PixelArea(0,0,20,20),dx:Int.min,dy:Int.max).fits(w,h),
          "region builder rejects unbounded offsets before address arithmetic")
    var frame=Picture(region:wire,epoch:39,id:12,parent:8)!
    frame.captureTime=1;frame.sendTime=2;frame.afterInput=24
    let full=frame.data
    let value=Picture(full)
    check(value?.isRegion==true && value?.parent==8 && value?.epoch==39 && value?.id==12 &&
          value?.disposable==true && value?.afterInput==24 && value?.data==full &&
          value?.payload==wire && value?.format()==nil,"region outer picture keeps input ordinal and parent")
    var force=full;force[17]|=16
    var effect=full;effect[17]&=0xdf
    var fake=full;fake[0]=0x81
    var badEpoch=full;badEpoch[8]=0
    check(Picture(force)==nil && Picture(effect)==nil && Picture(fake)==nil &&
          Picture(badEpoch)==nil && Picture(region:wire,epoch:1,id:12,parent:12)==nil &&
          Picture(region:wire,epoch:1,id:1,parent:0)==nil &&
          Picture(region:wire,epoch:1,id:12,parent:8)?.isRegion==true,
          "region cannot be key, repair, codec base or cross epoch")
    var trial=Control(.hello,version:Control.wireRevision)
    let plain=try! JSONEncoder().encode(trial)
    trial.regionRevision=RegionFrame.version
    let peer=try! JSONDecoder().decode(Control.self,from:JSONEncoder().encode(trial))
    check(!String(decoding:plain,as:UTF8.self).contains("regionRevision") &&
      peer.regionRevision==RegionFrame.version && peer.currentRevision,"optional negotiated region revision")
    let choice=RegionChoice(bytes:Data(count:730),shift:.none,literal:810)
    var policy=RegionBudget()
    check(policy.mode(allowed:false,afterBase:true,confirmed:true) == .video &&
          policy.mode(allowed:true,afterBase:true,confirmed:false) == .compare &&
          !policy.compare(choice,video:750,finished:true),"keep video on a tie or an ineligible path")
    policy.restart()
    _=policy.compare(choice,video:2000,finished:true)
    _=policy.compare(choice,video:1900,finished:true)
    check(policy.mode(allowed:true,afterBase:false,confirmed:false) == .video &&
          policy.mode(allowed:true,afterBase:true,confirmed:true) == .quick &&
          !policy.quick(RegionChoice(bytes:choice.bytes,shift:scroll,literal:1400)),
          "codec bypass requires confirmation and excludes moving pixels")
    policy.restart()
    _=policy.compare(choice,video:2000,finished:true)
    _=policy.compare(choice,video:1900,finished:true)
    let bounded=(0..<90).allSatisfy{_ in policy.quick(choice)}
    check(bounded && !policy.quick(choice) && policy.fast==90,
          "shortcuts have a hard limit and require a video refresh")
    var assembly=MediaAssembler()
    let parts=MediaPacket.fragments(full,epoch:39,id:12,protected:false)
    var reconstructed:Data?
    for packet in parts.reversed() {
      if let v=assembly.accept(packet,epoch:39,time:2) {reconstructed=v.1}
    }
    check(reconstructed==full,"region goes through ordinary datagram reassembly")
  }
}
