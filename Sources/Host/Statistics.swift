import Foundation
import CoreGraphics

// Opt-in for a short local test. No file is created before an authenticated
// client has acknowledged a frame. Store only numeric stream counters.
final class StreamStatistics {
  private let url: URL
  private var file: FileHandle?
  private var remaining = 16_000
  private let until = now() + 4 * 60 * 60
  init() {
    let folder = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
    url = folder.appendingPathComponent("stream-\(ProcessInfo.processInfo.processIdentifier).csv")
  }
  func record(_ row: String) {
    if remaining <= 0 || now() > until {
      close()
      return
    }
    if file == nil {
      let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { remaining = 0; return }
      file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try? file?.write(contentsOf: Data((Server.columns + "\n").utf8))
    }
    try? file?.write(contentsOf: Data((row + "\n").utf8))
    remaining -= 1
    if remaining == 0 { close() }
  }
  private func close() {
    try? file?.close()
    file = nil
    remaining = 0
  }
}

// Only used for paired measurements. Record the host's own remote pointer
// events, never other applications' input, keyboard data or button content.
final class RemoteMotionStatistics {
  private let output=DispatchQueue(label:"BlackRemote.motion.samples",qos:.utility)
  private let file:FileHandle
  private let deadline=now()+4*60*60
  private var remaining=32_000
  private struct Press {
    let position:CGPoint, time:Double, stamp:CGEventTimestamp
    var dragging=false
  }
  private var gesture=[Bool:Press]()
  init?() {
    guard CommandLine.arguments.contains("--stream-statistics") else {return nil}
    let url=FileManager.default.temporaryDirectory.appendingPathComponent("BlackRemote-\(getpid())-motion.csv")
    let fd=open(url.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
    guard fd>=0 else{return nil}
    file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    do {try file.write(contentsOf:Data("time,stage,kind,event_ns,x,y,dx,dy\n".utf8))}
    catch {return nil}
  }
  func landing(_ code:Int,_ dx:Double,_ dy:Double) {
    let t=now()
    guard remaining>0,t<deadline else {return}
    remaining-=1
    output.async { [file] in
      try? file.write(contentsOf:Data("\(t),2,\(code),0,0,0,\(Int(dx)),\(Int(dy))\n".utf8))
    }
  }
  func observe(_ kind: CGEventType,_ event:CGEvent,tap:Bool) {
    let t=now()
    guard remaining>0,t<deadline else{return}
    let point=event.location,stamp=event.timestamp
    if kind == .leftMouseDown {
      gesture[tap]=Press(position:point,time:t,stamp:stamp)
      return
    }
    guard let p=gesture[tap] else{return}
    if kind == .leftMouseUp {
      gesture[tap]=nil
      guard p.dragging else{return}
    } else if kind == .leftMouseDragged {
      gesture[tap]?.dragging=true
    } else {return}
    let dx=event.getIntegerValueField(.mouseEventDeltaX),dy=event.getIntegerValueField(.mouseEventDeltaY)
    remaining-=1
    output.async { [file] in
      let source=tap ? 1:0
      var line=p.dragging ? "" : "\(p.time),\(source),1,\(p.stamp),0,0,0,0\n"
      line+="\(t),\(source),\(kind == .leftMouseUp ? 3:2),\(stamp),"
      line+="\(point.x-p.position.x),\(point.y-p.position.y),\(dx),\(dy)\n"
      try? file.write(contentsOf:Data(line.utf8))
    }
  }
}

// Created only in an opted-in paired measurement. The first live sample
// opens the trace. Keep the file private and all formatting off the main
// queue. A slow disk may drop trace rows, never delay the actual movement.
final class SourceTimingStatistics {
  private struct Event {
    let stamp:CGEventTimestamp
    let kind:Int
    let start:Double
    let location:CGPoint
  }
  private var post:Event?
  private var pending=[(event:Event,epoch:UInt64,id:UInt64)]()
  func clearMotion() {
    post=nil
    pending.removeAll(keepingCapacity:false)
  }

  private func kind(_ type:CGEventType)->Int {
    switch type {
    case .mouseMoved: return 1
    case .leftMouseDragged:return 2
    case .scrollWheel:return 3
    default:return 0
    }
  }
  func beforePost(_ type:CGEventType,_ event:CGEvent) {
    let typeID=kind(type)
    post=typeID==0 ? nil:Event(stamp:event.timestamp,kind:typeID,start:now(),location:event.location)
  }
  // CGEvent has a zero timestamp before posting on some macOS versions.
  // Use only echoes already matched by LocalPriority to our private marker.
  // Check order, type and subpixel position. No positions leave memory.
  func echo(_ type:CGEventType,_ event:CGEvent) {
    let action=kind(type)
    guard action>0,!pending.isEmpty else{return}
    let t=now(),stamp=event.timestamp,p=event.location
    let delivered=Double(stamp)*1e-9
    guard let i=pending.firstIndex(where:{ pair in
      let e=pair.event
      return e.kind==action && delivered>=e.start-0.0001 && t-e.start<0.35
        && (e.stamp==0 || e.stamp==stamp)
        && abs(e.location.x-p.x)<0.002 && abs(e.location.y-p.y)<0.002
    }) else {return}
    let item=pending[i]
    pending.removeFirst(i+1)
    write(Server.Observation(epoch:item.epoch,id:item.id,receive:item.event.start,
                             finish:t,action:action+3))
  }
  private let output=DispatchQueue(label:"BlackRemote.source.samples",qos:.utility)
  private let available=DispatchSemaphore(value:512)
  private var file:FileHandle?
  private var remaining=240_000
  private let deadline=now()+4*60*60
  private var skipped=0
  private var failed=false

  func record(_ r:Server.Observation) {
    if r.action>0 {
      if let post,post.kind==r.action {
        if pending.first?.epoch != r.epoch {pending.removeAll(keepingCapacity:true)}
        pending.removeAll {post.start-$0.event.start>0.35}
        if pending.count>=64 {pending.removeFirst(16)}
        pending.append((post,r.epoch,r.id))
      }
      post=nil
    }
    write(r)
  }
  private func write(_ r:Server.Observation) {
    guard remaining>0,now()<deadline else{return}
    guard available.wait(timeout:.now()) == .success else {skipped+=1;return}
    remaining-=1
    let lost=skipped
    output.async { [self] in
      defer {available.signal()}
      guard !failed else{return}
      do {
        if file==nil {
          let name="BlackRemote-\(getpid())-source.csv"
          let url=FileManager.default.temporaryDirectory.appendingPathComponent(name)
          let fd=open(url.path,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0o600)
          guard fd>=0 else{failed=true;return}
          file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
          let header="epoch,id,receive,finish,action,focus,after,capture,submit,bytes,wire,path,layer,queued,skipped\n"
          try file?.write(contentsOf:Data(header.utf8))
        }
        let line="\(r.epoch),\(r.id),\(r.receive),\(r.finish),\(r.action),\(r.focus),\(r.after),"
          + "\(r.capture),\(r.submit),\(r.bytes),\(r.wire),\(r.path),\(r.layer),\(r.queued),\(lost)\n"
        try file?.write(contentsOf:Data(line.utf8))
      } catch {
        failed=true
        file=nil
      }
    }
  }
}
