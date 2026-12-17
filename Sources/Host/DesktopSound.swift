import AVFoundation
import Foundation
import ScreenCaptureKit

// Separate audio delivery from frame capture. An inactive session never
// encodes samples. Switching foregrounds discards partial codec buffers.
final class DesktopFeed:NSObject,SCStreamOutput {
  let queue=DispatchQueue(label:"BlackRemote.sound.system",qos:.userInitiated)
  private var encoder:SoundEncoder?
  private var generation:UInt64=0
  func open(_ session:UInt64,to send:@escaping(Data)->Void) {
    queue.async { [weak self] in
      guard let self else{return}
      self.generation=session
      self.encoder=SoundEncoder(channels:2,send:send)
    }
  }
  func close() {
    queue.async { [weak self] in self?.encoder=nil;self?.generation=0 }
  }
  func stream(_ stream:SCStream,didOutputSampleBuffer data:CMSampleBuffer,of type:SCStreamOutputType) {
    guard type == .audio,generation>0,let encoder else{return}
    encoder.ingest(data)
  }
}

final class DesktopSound {
  let feed=DesktopFeed()
  private let epoch:UInt64
  private weak var link:PipeLink?
  private weak var media:MediaSender?
  private let permitted:()->Bool
  private var session:UInt64=0
  private var request:UInt64=0
  private var lastUpdate=0.0
  private var lastDemand=0.0
  private var sender=SoundSender()
  private var voice:SoundReceiver?
  private var input:RemoteMicrophone?
  private var closed=false

  init(epoch:UInt64,link:PipeLink,media:MediaSender?,permitted:@escaping()->Bool) {
    self.epoch=epoch;self.link=link;self.media=media;self.permitted=permitted
    media?.soundReceived = { [weak self] data,e in self?.receive(data,epoch:e) }
  }
  private var active:Bool {
    !closed && session>0 && now()-lastUpdate<1.35 && link?.closed==false && permitted()
  }
  var readingVoice:Bool { request != 0 && active }
  func control(_ m:Control,shown:Bool) {
    guard !closed,m.epoch==epoch,m.kind == .sound,m.voiceRequested==nil else{return}
    if let body=m.soundPayload {
      if m.id==0,m.visible==nil {receive(body,epoch:m.epoch)}
      return
    }
    guard m.id>0,let visible=m.visible else{return}
    if !visible {
      if m.id==session {suspend()}
      return
    }
    guard permitted(),shown || m.id==session else{return}
    lastUpdate=now()
    if session != m.id {
      suspend()
      session=m.id
      let id=m.id
      feed.open(id) { [weak self] data in
        let time=now()
        DispatchQueue.main.async { [weak self] in
          guard let self,self.session==id,self.active,let link=self.link else{return}
          let media=self.media
          self.sender.send(data,epoch:self.epoch,request:id,desktop:true,time:time,
            datagrams:media?.ready==true,link:link,udp:{media?.sound($0,epoch:$1)==true})
        }
      }
      let input=RemoteMicrophone { [weak self] in
        guard let self else {return false}
        return self.session==id && self.active
      }
      self.input=input
      SoundTrace.note(16,1)
      input.start { [weak self,weak input] wanted in
        guard let self,let input,self.input === input,self.session==id else{return}
        self.demand(wanted)
      }
    }
  }
  func tick() {
    guard session>0 else{return}
    guard active else{suspend();return}
    if request>0,now()-lastDemand>=0.28 {announce(true)}
  }
  private func announce(_ wanted:Bool) {
    guard request>0,let link,!link.closed else{return}
    var lease=Control(.sound,epoch:epoch,id:request)
    lease.soundSession=session
    lease.voiceRequested=wanted
    lease.voiceUDP=media?.ready==true
    lastDemand=now()
    link.send(lease)
  }
  private func demand(_ wanted:Bool) {
    guard wanted != (request != 0) else{return}
    if wanted {
      guard active else{return}
      let id=UInt64.random(in:1...UInt64.max)
      request=id
      voice=SoundReceiver(channels:1) { [weak self] buffer in
        guard let samples=buffer.floatChannelData?[0] else{return}
        let mono=Data(bytes:samples,count:Int(buffer.frameLength)*MemoryLayout<Float>.size)
        let decoded=now()
        DispatchQueue.main.async { [weak self] in
          guard let self,self.request==id,self.active,now()-decoded<0.10 else{return}
          self.input?.push(mono)
        }
      }
      announce(true)
    } else {
      announce(false)
      request=0
      voice?.stop();voice=nil
    }
    SoundTrace.note(23,wanted ? 1:0)
  }
  private func receive(_ data:Data,epoch e:UInt64) {
    guard e==epoch,request != 0,active,let voice,
          let p=SoundPacket(data,epoch:e,request:request) else{return}
    voice.accept(p)
  }
  private func suspend() {
    guard session>0 else{return}
    demand(false)
    session=0
    feed.close()
    sender=SoundSender()
    let old=input
    input=nil
    old?.stop()
    SoundTrace.note(16,0)
  }
  func stop() {
    guard !closed else{return}
    closed=true
    media?.soundReceived=nil
    suspend()
  }
  deinit {stop()}
}
