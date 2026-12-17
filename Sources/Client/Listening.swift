import AVFoundation
import CoreAudio
import Foundation

// Nothing is attached to the default output while idle. Never set a
// hardware device, sample rate, gain or global default on the viewer.
final class DesktopSpeakers {
  private let queue=DispatchQueue(label:"BlackRemote.sound.output",qos:.userInitiated)
  private var engine:AVAudioEngine?
  private var player:AVAudioPlayerNode?
  private var deviceChange:NSObjectProtocol?
  private var serial:UInt64=0
  private var queued=0
  private var playing=false
  private var retryAt=0.0
  private var stopped=false

  // The first ScreenCaptureKit callback can contain 120-160 ms of PCM.
  // Build the output graph once, off main, when the actual viewer is in
  // focus. Do not tear the device down between short notification sounds.
  func prepare() {
    queue.async { [weak self] in
      guard let self,!self.stopped,self.engine==nil,let format=SoundFormat.pcm(2) else{return}
      _=self.open(format)
    }
  }
  func receive(_ buffer:AVAudioPCMBuffer) {
    let made=now()
    queue.async { [weak self] in
      guard let self,!self.stopped,now()-made<0.13 else{return}
      self.play(buffer)
    }
  }
  func stop() {
    queue.async { [self] in stopped=true;releaseEngine() }
  }
  private func releaseEngine() {
    serial &+= 1
    if let deviceChange { NotificationCenter.default.removeObserver(deviceChange) }
    deviceChange=nil
    player?.stop();engine?.stop()
    player=nil;engine=nil;queued=0;playing=false
  }
  private func open(_ format:AVAudioFormat)->Bool {
    guard now()>=retryAt else{return false}
    let engine=AVAudioEngine()
    let output=engine.outputNode.outputFormat(forBus:0)
    guard output.channelCount>0,output.sampleRate>0 else{retryAt=now()+0.5;return false}
    let player=AVAudioPlayerNode()
    engine.attach(player)
    engine.connect(player,to:engine.mainMixerNode,format:format)
    engine.prepare()
    do { try engine.start() }
    catch {retryAt=now()+0.5;SoundTrace.note(12,-1);return false}
    self.engine=engine;self.player=player
    let generation=serial
    deviceChange=NotificationCenter.default.addObserver(forName:.AVAudioEngineConfigurationChange,
      object:engine,queue:nil) { [weak self] _ in
        self?.queue.async { [weak self] in
          guard let self,self.serial==generation else{return}
          self.releaseEngine()
        }
    }
    SoundTrace.note(12,1)
    return true
  }
  private func play(_ pcm:AVAudioPCMBuffer) {
    if let engine,!engine.isRunning {releaseEngine()}
    guard (engine != nil || open(pcm.format)),let player else{return}
    // dataPlayedBack includes the output device latency. Leave room
    // for one full screen-audio burst plus the playback already in flight.
    // Start with two packets, never wait for the upper bound.
    guard queued<15 else{SoundTrace.note(13);return}
    let generation=serial
    queued+=1
    player.scheduleBuffer(pcm,completionCallbackType:.dataPlayedBack) { [weak self] _ in
      self?.queue.async { [weak self] in
        guard let self,self.serial==generation else{return}
        self.queued=max(0,self.queued-1)
        SoundTrace.note(14,self.queued)
      }
    }
    if !playing {
      if queued>=2 {start(generation)}
      else {
        queue.asyncAfter(deadline:.now()+0.026) { [weak self] in self?.start(generation) }
      }
    }
  }
  private func start(_ generation:UInt64) {
    guard generation==serial,!playing,queued>0,engine?.isRunning==true else{return}
    player?.play();playing=true
  }
}

// This object exists for one remote read request. The expiry runs on the
// capture queue so a stalled UI cannot keep the microphone open indefinitely.
final class LiveMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  private let io=DispatchQueue(label:"BlackRemote.sound.microphone",qos:.userInitiated)
  private let gate=NSLock()
  private var until=0.0
  private var cancelled=false
  private var requested=false
  private var session:AVCaptureSession?
  private var output:AVCaptureAudioDataOutput?
  private var watch:AudioObjectPropertyListenerBlock?
  private var retry=0.0
  private var deviceID:String?
  private var timer:DispatchSourceTimer?
  private var encoder:SoundEncoder?
  private let send:(Data)->Void

  init(_ send:@escaping(Data)->Void) {self.send=send;super.init()}
  private var authorized:Bool {
    gate.lock();defer{gate.unlock()}
    return !cancelled && now()<until
  }
  func renew() {
    gate.lock()
    guard !cancelled else{gate.unlock();return}
    until=now()+1.15
    gate.unlock()
    guard !requested else{return}
    requested=true
    let permission=AVCaptureDevice.authorizationStatus(for:.audio)
    if permission == .authorized { prepare() }
    else if permission == .notDetermined {
      AVCaptureDevice.requestAccess(for:.audio) { [weak self] yes in
        if yes {self?.prepare()} else {SoundTrace.note(22,-1)}
      }
    } else {SoundTrace.note(22,-1)}
  }
  func stop() {
    gate.lock();cancelled=true;until=0;gate.unlock()
    io.async { [self] in clean() }
  }
  private func prepare() {
    io.async { [weak self] in
      guard let self,self.authorized,self.timer==nil else{return}
      let timer=DispatchSource.makeTimerSource(queue:self.io)
      timer.schedule(deadline:.now(),repeating:.milliseconds(100),leeway:.milliseconds(10))
      timer.setEventHandler { [weak self] in
        guard let self else{return}
        guard self.authorized else{self.clean();return}
        if self.session?.isRunning != true,now()>=self.retry {
          self.closeDevice()
          self.begin()
        }
      }
      self.timer=timer;timer.resume()
      self.observeDevice()
    }
  }
  private static var selector:AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultInputDevice,
      mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
  }
  private func observeDevice() {
    let observer:AudioObjectPropertyListenerBlock = { [weak self] _,_ in
      guard let self,self.authorized,self.session != nil else{return}
      guard AVCaptureDevice.default(for:.audio)?.uniqueID != self.deviceID else{return}
      self.closeDevice();self.retry=now()+0.2
    }
    var address=Self.selector
    if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
         &address,io,observer)==noErr {watch=observer}
  }
  private func begin() {
    retry=now()+1.0
    guard authorized,AVCaptureDevice.authorizationStatus(for:.audio) == .authorized,
          let device=AVCaptureDevice.default(for:.audio),
          !device.localizedName.hasPrefix("Black Remote"),
          !device.uniqueID.hasPrefix("org.blackremote.community"),
          let source=try? AVCaptureDeviceInput(device:device) else{SoundTrace.note(22,-2);return}
    let capture=AVCaptureSession()
    let out=AVCaptureAudioDataOutput()
    out.audioSettings=[
      AVFormatIDKey:kAudioFormatLinearPCM,
      AVSampleRateKey:SoundFormat.rate, AVNumberOfChannelsKey:1,
      AVLinearPCMBitDepthKey:32,AVLinearPCMIsFloatKey:true,
      AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false
    ]
    guard capture.canAddInput(source) else{return}
    capture.addInput(source)
    guard capture.canAddOutput(out) else{return}
    capture.addOutput(out)
    guard let encoder=SoundEncoder(channels:1,send:send),authorized else{return}
    self.encoder=encoder
    deviceID=device.uniqueID
    session=capture;output=out
    out.setSampleBufferDelegate(self,queue:io)
    capture.startRunning()
    if !authorized || !capture.isRunning {closeDevice();return}
    SoundTrace.note(22,1)
  }
  private func clean() {
    timer?.cancel();timer=nil
    if let watch {
      var address=Self.selector
      _=AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
            &address,io,watch)
      self.watch=nil
    }
    closeDevice()
  }
  private func closeDevice() {
    output?.setSampleBufferDelegate(nil,queue:nil)
    if let session {session.stopRunning();SoundTrace.note(22,0)}
    session=nil;output=nil;encoder=nil;deviceID=nil
  }
  func captureOutput(_ output:AVCaptureOutput,didOutput sampleBuffer:CMSampleBuffer,
                     from connection:AVCaptureConnection) {
    guard authorized,self.output === output else{return}
    encoder?.ingest(sampleBuffer)
  }
}
