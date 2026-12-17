import Foundation
import AppKit
import QuartzCore

// Opt-in numeric telemetry for a short local trial. Never collect text, key
// codes, images, endpoint names or pairing data. Zero timestamps do not count.
final class ClientStatistics {
  private let start = now()
  private var count = 0
  private var file: FileHandle?, meter: FileHandle?
  private var opening:FileHandle?
  private var display:CADisplayLink?
  func traceOpening(on screen:NSScreen) {
    guard opening != nil,now()<openingUntil else{return}
    display?.invalidate()
    let link=screen.displayLink(target:self,selector:#selector(beat(_:)))
    display=link
    link.add(to:.main,forMode:.common)
    DispatchQueue.main.asyncAfter(deadline:.now()+4) { [weak self,weak link] in
      guard let self,let link, self.display === link else{return}
      link.invalidate()
      self.display=nil
    }
  }
  @objc private func beat(_ link:CADisplayLink) {
    let t=now()
    guard t<openingUntil else{link.invalidate();display=nil;return}
    note("vblank",at:t,from:link.timestamp,to:link.targetTimestamp)
  }
  private var openingUntil = -Double.infinity
  private func note(_ stage:String,at t:Double,id:UInt64=0,from a:Double=0,to b:Double=0,
                    offset:Double=0,rtt:Double=0,bytes:Int=0,udp:Bool=false) {
    guard t<=openingUntil,let opening else{return}
    let row="\(stage),\(t),\(id),\(a),\(b),\(offset),\(rtt),\(bytes),\(udp ? 1:0)\n"
    writer.async {try? opening.write(contentsOf:Data(row.utf8))}
  }
  private var metered = 0
  private let writer=DispatchQueue(label:"BlackRemote.statistics.file",qos:.utility)
  private struct Frame {
    let packet:Viewer.Timing
    var received:Double {packet.received}
    var host:Double {packet.hostSend-packet.hostCapture}
    var capture:Double {packet.hostCapture>0 && packet.rtt>0 ? packet.hostCapture+packet.offset : 0}
    var decoded=0.0
    var delivered=0.0
  }
  private struct Slice {
    var since=now(), bytes=0, rx=0, decoded=0, shown=0, duplicates=0, discarded=0
    var decode=[Double](), display=[Double](), age=[Double](), host=[Double](), gaps=[Double]()
    var input=[Double]()
    func quantiles(_ a:[Double])->String {
      guard !a.isEmpty else {return ",,"}
      let v=a.sorted()
      let p50=v[Int(ceil(Double(v.count)*0.50))-1]
      let p95=v[Int(ceil(Double(v.count)*0.95))-1]
      return String(format:",%.2f,%.2f",p50*1000,p95*1000)
    }
  }
  private var slice = Slice()
  private var frames=[UInt64:Frame](), clicks=[UInt64:Double]()
  private var epoch:UInt64=0, presentedID:UInt64=0
  private var lastShown=0.0, rtt=0.0, firstAge:Double?
  private var totalRX=0, totalDecoded=0, totalShown=0, missed=0
  private var w=0, h=0
  private static let columns = "ms,event,max_decoder_depth,refreshes,obsolete,largest_idr_bytes"
    + ",interval_s,width,height,rx,decoded,unique_shown,repeats,discarded,shown_fps,mbps"
    + ",rx_total,decoded_total,shown_total,missing_total,pending_display,rtt_ms,first_age_est_ms"
    + ",decode_p50_ms,decode_p95_ms,display_p50_ms,display_p95_ms,age_est_p50_ms,age_est_p95_ms"
    + ",host_p50_ms,host_p95_ms,gap_p50_ms,gap_p95_ms,input_p50_ms,input_p95_ms,path,udp_received,fec_repaired,repair_requests"
    + ",burst_replaced,burst_expired,order_coalesced"
  init?() {
    guard CommandLine.arguments.contains("--stream-statistics") else { return nil }
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("BlackRemote-\(ProcessInfo.processInfo.processIdentifier).csv")
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    file = handle
    let logPath=url.deletingPathExtension().path+"-opening.csv"
    let log=open(logPath,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
    if log>=0 {
      opening=FileHandle(fileDescriptor:log,closeOnDealloc:true)
      try? opening?.write(contentsOf:Data("stage,time,id,hostCapture,hostSend,offset,rtt,bytes,udp\n".utf8))
    }
    try? handle.write(contentsOf: Data((Self.columns+"\n").utf8))
    let times=url.deletingPathExtension().path+"-presented.csv"
    let samples=open(times,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
    if samples>=0 {
      meter=FileHandle(fileDescriptor:samples,closeOnDealloc:true)
      try? meter?.write(contentsOf:Data("epoch,id,presentedTime,received,decoded,submitted,hostCapture,hostSend,hostToWhite,clockRTT,bytes,width,height,udp,region,disposable,afterInput,admitted,delivered\n".utf8))
    }
  }
  func attach(_ session: Viewer) {
    session.launchClock = { [weak self] sent,received,host,pong in
      self?.note(pong ? "pong":"clock",at:received,to:host,offset:(sent+received)*0.5-host,rtt:received-sent)
    }
    session.timing = { [weak self, weak session] p in
      guard let self, self.file != nil else {return}
      if self.epoch != p.epoch { self.reset(p.epoch) }
      let t=p.received
      self.note("packet",at:t,id:p.id,from:p.hostCapture,to:p.hostSend,offset:p.offset,rtt:p.rtt,bytes:p.bytes,udp:p.udp)
      self.note("admit",at:p.admitted,id:p.id)
      self.frames[p.id]=Frame(packet:p)
      self.slice.rx+=1; self.slice.bytes+=p.bytes; self.rtt=p.rtt; self.totalRX+=1
      if self.frames.count>128, let old=self.frames.keys.min() {
        self.frames[old]=nil;self.missed+=1
      }
      if t-self.slice.since>=1 {self.write("sample",session);self.slice=Slice()}
    }
    session.decompressed = { [weak self] e,n,t in
      guard let self,self.file != nil,e==self.epoch,let f=self.frames[n] else {return}
      self.frames[n]?.decoded=t
      self.note("unpack",at:t,id:n)
      self.slice.decoded+=1
      self.totalDecoded+=1
      self.slice.decode.append(t-f.received)
    }
    session.deliveredTiming = { [weak self] e,n,t in
      guard let self,self.file != nil,e==self.epoch else {return}
      self.frames[n]?.delivered=t
      self.note("displayQueue",at:t,id:n)
    }
    session.clickSent = { [weak self] n,t in
      guard let self,self.file != nil else {return}
      if self.clicks.count>=64 { self.clicks.removeAll() }
      self.clicks[n]=t
    }
    session.applied = { [weak self] n in
      guard let self,self.file != nil,let sent=self.clicks.removeValue(forKey:n) else {return}
      self.slice.input.append(now()-sent)
    }
  }
  private func reset(_ e:UInt64) {
    frames.removeAll(keepingCapacity:true)
    clicks.removeAll(keepingCapacity:true)
    epoch=e; presentedID=0; lastShown=0;firstAge=nil
    totalRX=0;totalDecoded=0;totalShown=0;missed=0
    w=0;h=0;rtt=0;slice=Slice()
  }
  func discarded(_ e:UInt64) {
    if epoch==e { slice.discarded+=1 }
  }
  func presentation(_ e:UInt64,_ id:UInt64,_ t:Double,_ width:Int,_ height:Int,_ submission:Double) {
    guard file != nil, t>0, epoch==e else {return}
    // Consecutive drawables can report the very same display refresh.
    // Count each physical presentation at most once, even for distinct IDs.
    guard id>presentedID, t>lastShown else {slice.duplicates+=1;return}
    guard let f=frames[id] else {return}
    w=width;h=height
    for k in frames.keys where k<id {frames[k]=nil;missed+=1}
    frames[id]=nil
    presentedID=id
    if let meter,metered<864_000 {
      metered+=1
      let p=f.packet
      let line="\(e),\(id),\(t),\(p.received),\(f.decoded),\(submission),"
        + "\(p.hostCapture),\(p.hostSend),\(p.offset),\(p.rtt),\(p.bytes),\(width),\(height),\(p.udp ? 1 : 0)\n"
      let output=String(line.dropLast())+",\(p.region ? 1:0),\(p.independent ? 1:0),\(p.afterInput),\(p.admitted),\(f.delivered)\n"
      writer.async {try? meter.write(contentsOf:Data(output.utf8))}
    }
    slice.shown+=1;totalShown+=1
    if f.decoded>0 && t>=f.decoded {slice.display.append(t-f.decoded)}
    if lastShown>0 && t>lastShown {slice.gaps.append(t-lastShown)}
    if f.capture>0 && t>=f.capture {
      slice.age.append(t-f.capture)
      slice.host.append(f.host)
      if firstAge == nil {firstAge=t-f.capture}
    }
    lastShown=t
  }
  func write(_ event: String, _ session: Viewer? = nil) {
    guard let file else {return}
    let t=now()
    if event=="connect" {openingUntil=t+5}
    if event != "sample" {note(event,at:t)}
    guard count < 32_000, now() - start < 14_400 else {
      let finished=meter
      writer.async {try? file.close();try? finished?.close()}
      self.file = nil
      meter=nil
      reset(0)
      return
    }
    if event=="starting" {reset(session?.epoch ?? 0)}
    let dt=max(0.001,now()-slice.since)
    var s = "\(Int((now() - start) * 1000)),\(event),\(session?.peakDepth ?? 0),\(session?.refreshes ?? 0),\(session?.skipped ?? 0),\(session?.biggestIDR ?? 0)"
    s+=String(format:",%.4f,%d,%d,%d,%d,%d,%d,%d,%.2f,%.3f",dt,w,h,slice.rx,slice.decoded,
      slice.shown,slice.duplicates,slice.discarded,Double(slice.shown)/dt,Double(slice.bytes)*8e-6/dt)
    s+=",\(totalRX),\(totalDecoded),\(totalShown),\(missed),\(frames.count),"
    s+=String(format:"%.2f,",rtt*1000)+(firstAge.map{String(format:"%.2f",$0*1000)} ?? "")
    for a in [slice.decode,slice.display,slice.age,slice.host,slice.gaps,slice.input] {
      s+=slice.quantiles(a)
    }
    s += ",\(session?.path ?? "-"),\(session?.udpReceived ?? 0),\(session?.fecRepairs ?? 0),\(session?.repairRequests ?? 0)"
    s += ",\(session?.burstReplaced ?? 0),\(session?.burstExpired ?? 0),\(session?.burstCoalesced ?? 0)"
    let record=Data((s+"\n").utf8)
    writer.async {try? file.write(contentsOf:record)}
    count += 1
    if ["offline","background","local","locked","stop"].contains(event) {reset(0)}
  }
}
