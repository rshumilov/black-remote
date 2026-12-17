import Foundation

// Scoped to a single frontmost, visible viewer and a single ownership epoch.
// A renewed microphone request must arrive on that same authenticated link.
final class ViewerSound {
  private let epoch:UInt64
  private let session=UInt64.random(in:1...UInt64.max)
  private weak var link:PipeLink?
  private weak var media:MediaPort?
  private let receiver:SoundReceiver
  private var sender=SoundSender()
  private var lastUpdate=0.0
  private var lastRequest=0.0
  private var request:UInt64=0
  private var microphone:LiveMicrophone?
  private var udp=false
  private var active=true

  init(epoch:UInt64,link:PipeLink,media:MediaPort?) {
    self.epoch=epoch;self.link=link;self.media=media
    let speakers=DesktopSpeakers()
    receiver=SoundReceiver(channels:2,deliver:speakers.receive,finished:speakers.stop)
    speakers.prepare()
    media?.soundReceived = { [weak self] data,e in self?.receive(data,epoch:e) }
  }

  private func announce(_ value:Bool) {
    guard let link,!link.closed else{return}
    lastUpdate=now()
    link.send(Control(.sound,epoch:epoch,id:session,visible:value))
    SoundTrace.note(15,value ? 1:0)
  }
  func tick() {
    guard active,let link,!link.closed else{return}
    let t=now()
    if request != 0 && t-lastRequest>1 {endVoice()}
    if t-lastUpdate>=0.35 {announce(true)}
  }
  func stop() {
    guard active else{return}
    active=false
    endVoice()
    receiver.stop()
    media?.soundReceived=nil
    announce(false)
  }
  deinit {stop()}

  private func endVoice() {
    request=0
    microphone?.stop()
    microphone=nil
    sender=SoundSender()
  }
  private func receive(_ data:Data,epoch e:UInt64) {
    guard active,e==epoch,let p=SoundPacket(data,epoch:e,request:session) else{return}
    receiver.accept(p)
  }

  func control(_ m:Control) {
    guard active,m.epoch==epoch,m.kind == .sound else{return}
    if let data=m.soundPayload {
      guard m.voiceRequested==nil,m.id==0 else{return}
      receive(data,epoch:m.epoch)
      return
    }
    guard m.soundSession==session,m.id>0,let wanted=m.voiceRequested else{return}
    if !wanted {
      if request==m.id {endVoice()}
      return
    }
    if request != m.id || now()-lastRequest>1 {
      endVoice()
      let id=m.id
      request=id
      microphone=LiveMicrophone { [weak self] data in
        let captured=now()
        DispatchQueue.main.async { [weak self] in
          guard let self,self.active,self.request==id,let link=self.link,
                !link.closed,now()-self.lastRequest<1 else{return}
          let media=self.media
          self.sender.send(data,epoch:self.epoch,request:id,time:captured,
            datagrams:self.udp,link:link,udp:{media?.sound($0,epoch:$1)==true})
        }
      }
    }
    udp=m.voiceUDP==true
    lastRequest=now()
    microphone?.renew()
  }
}
