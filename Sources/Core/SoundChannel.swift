import AVFoundation
import Foundation

// The desktop token changes whenever the viewer regains focus. In the
// reverse direction a new token is issued for each microphone reader.
struct SoundPacket {
  static let revision:UInt8 = 2
  static let size = 35
  let epoch:UInt64,number:UInt64,request:UInt64,stamp:Double
  let current:Data
  let previous:Data?
  init?(_ bytes:Data,epoch:UInt64,request:UInt64) {
    guard bytes.count > Self.size,bytes.count<=1536,bytes.first==MediaPacket.sound,
      bytes.number(1) as UInt64==epoch,epoch>0,request>0,
      bytes.number(17) as UInt64==request else{return nil}
    let seq:UInt64=bytes.number(9)
    let time=Double(bitPattern:bytes.number(25))
    let n=Int(bytes.number(33) as UInt16)
    let tail=bytes.count-Self.size-n
    guard seq>0,seq<UInt64.max,time.isFinite,time>0,
      (1...1276).contains(n),(0...1276).contains(tail),tail==0 || seq>1 else{return nil}
    self.epoch=epoch;self.request=request;number=seq;stamp=time
    current=Data(bytes.dropFirst(Self.size).prefix(n))
    previous=tail>0 ? Data(bytes.suffix(tail)):nil
  }
}

// Only encrypted data paths from the existing desktop session are used.
// The small copy of the prior packet repairs one loss with no round trip.
struct SoundSender {
  private var serial:UInt64=0
  private var previous:(bytes:Data,time:Double)?
  mutating func send(_ data:Data,epoch:UInt64,request:UInt64,desktop:Bool=false,time:Double,
                     datagrams:Bool,link:PipeLink,udp:(Data,UInt64)->Bool) {
    guard epoch>0,request>0,serial<UInt64.max-1,(1...1276).contains(data.count),
          !link.closed,now()-time<0.12 else{return}
    serial+=1
    var packet=Data(capacity:SoundPacket.size+data.count)
    packet.append(MediaPacket.sound)
    packet.put(epoch);packet.put(serial);packet.put(request);packet.put(time.bitPattern)
    packet.put(UInt16(data.count));packet.append(data)
    let limit=MediaPacket.mtu-MediaCipher.overhead
    let original=packet.count
    let sent:Bool
    if datagrams,original<=limit {
      if let last=previous,time>=last.time,time-last.time<0.039,
         original+last.bytes.count<=limit {packet.append(last.bytes)}
      sent=udp(packet,epoch)
    } else {sent=false}
    previous=(data,time)
    let kind:Int
    if sent {kind=1}
    else {kind=link.sendSound(Data(packet.prefix(original)),epoch:epoch) ? 2:0}
    SoundTrace.note(desktop ? 10:20,kind,data.count)
  }
}

// A short-lived, bounded receiver. Conversion and audio-unit setup never
// block display, keyboard or event delivery. No audio bytes go to logs.
final class SoundReceiver {
  private let worker=DispatchQueue(label:"BlackRemote.sound.decode",qos:.userInitiated)
  private let room:DispatchSemaphore
  private let gate=NSLock()
  private var active=true
  private var high:UInt64=0
  private var lastArrival=0.0,smallestDelta=Double.infinity
  private var codec:SoundDecoder?
  private let channels:UInt32
  private let deliver:(AVAudioPCMBuffer)->Void
  private let finished:()->Void
  init(channels:UInt32, deliver:@escaping(AVAudioPCMBuffer)->Void,finished:@escaping()->Void={}) {
    self.channels=channels
    room=DispatchSemaphore(value:channels==2 ? 16:8)
    self.deliver=deliver
    self.finished=finished
  }
  private var live:Bool {gate.lock();defer{gate.unlock()};return active}
  func stop() {
    gate.lock()
    guard active else {gate.unlock();return}
    active=false
    gate.unlock()
    worker.async { [finished] in finished() }
  }
  deinit {stop()}
  func accept(_ packet:SoundPacket) {
    guard live,room.wait(timeout:.now()) == .success else{return}
    let t=now()
    worker.async { [weak self,room] in
      defer{room.signal()}
      guard let self,self.live,now()-t<0.14,packet.number>self.high else{return}
      let delta=t-packet.stamp
      // The two clocks need not be synchronized. Compare relative delay
      // with the fastest sample from this talk spurt.
      if t-self.lastArrival>0.85 {self.smallestDelta=delta}
      self.smallestDelta=min(delta,self.smallestDelta)
      let excess=delta-self.smallestDelta
      if excess>0.22 {return}
      self.lastArrival=t
      if self.codec==nil {self.codec=SoundDecoder(channels:self.channels)}
      guard let codec=self.codec else{return}
      if packet.number==self.high+2,let backup=packet.previous,excess<0.12,
         let b=codec.decode(backup),self.live {self.deliver(b)}
      self.high=packet.number
      guard let buffer=codec.decode(packet.current),self.live else{return}
      self.deliver(buffer)
      if SoundTrace.enabled {SoundTrace.note(self.channels==2 ? 11:21,Int(buffer.frameLength),
        Int(min(1,SoundFormat.peak(buffer))*10000))}
    }
  }
}

// Opt-in local counters for real-session verification. Never sample values,
// filenames, process names, application text, or microphone content.
enum SoundTrace {
  static let enabled=CommandLine.arguments.contains("--sound-statistics") ||
    CommandLine.arguments.contains("--stream-statistics")
  private static let records=DispatchQueue(label:"BlackRemote.sound.metrics",qos:.utility)
  private static var remaining=60_000
  private static let file:FileHandle? = {
    guard enabled else{return nil}
    let u=FileManager.default.temporaryDirectory.appendingPathComponent("BlackRemote-\(getpid())-sound.csv")
    let fd=open(u.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
    guard fd>=0 else{return nil}
    return FileHandle(fileDescriptor:fd,closeOnDealloc:true)
  }()
  static func note(_ kind:Int,_ value:Int=0,_ extra:Int=0) {
    guard enabled else{return}
    let when=now()
    records.async {
      guard remaining>0,let file else{return}
      remaining-=1
      try? file.write(contentsOf:Data("\(when),\(kind),\(value),\(extra)\n".utf8))
    }
  }
}
