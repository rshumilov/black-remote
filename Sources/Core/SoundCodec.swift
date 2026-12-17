import AVFoundation
import AudioToolbox
import CoreMedia
import Foundation

// One Opus packet covers 20 ms at 48 kHz. Each direction has an independent
// converter. Converters, partial buffers and resampler state die with a stream.
enum SoundFormat {
  static let frames: AVAudioFrameCount = 960
  static let rate: Double = 48_000
  static func pcm(_ channels: UInt32) -> AVAudioFormat? {
    guard channels == 1 || channels == 2 else {return nil}
    return AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)
  }
  static func opus(_ channels: UInt32) -> AVAudioFormat? {
    var fmt = AudioStreamBasicDescription(mSampleRate:rate,mFormatID:kAudioFormatOpus,
      mFormatFlags:0,mBytesPerPacket:0,mFramesPerPacket:frames,mBytesPerFrame:0,
      mChannelsPerFrame:channels,mBitsPerChannel:0,mReserved:0)
    return AVAudioFormat(streamDescription:&fmt)
  }
  static func peak(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let planes=buffer.floatChannelData else{return 0}
    var maxValue:Float=0
    for i in 0..<Int(buffer.format.channelCount) {
      for k in 0..<Int(buffer.frameLength) {maxValue=max(maxValue,abs(planes[i][k]))}
    }
    return maxValue
  }
}

final class SoundEncoder {
  private let pcm: AVAudioFormat
  private let converter: AVAudioConverter
  private let output: AVAudioCompressedBuffer
  private let pending: AVAudioPCMBuffer
  private var resampler: AVAudioConverter?
  private var quiet=0
  private var used=0
  private let send: (Data) -> Void

  init?(channels:UInt32, send:@escaping (Data)->Void) {
    guard let format=SoundFormat.pcm(channels),let coded=SoundFormat.opus(channels),
          let enc=AVAudioConverter(from:format,to:coded),
          let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:SoundFormat.frames)
          else{return nil}
    pcm=format
    converter=enc
    enc.primeMethod = .none
    enc.bitRate=channels==2 ? 112_000:32_000
    pending=block
    output=AVAudioCompressedBuffer(format:coded,packetCapacity:1,
      maximumPacketSize:max(1276,enc.maximumOutputPacketSize))
    self.send=send
  }

  func ingest(_ buffer:CMSampleBuffer) {
    let count=CMSampleBufferGetNumSamples(buffer)
    guard CMSampleBufferDataIsReady(buffer),count>0,count<=16_384,
          let fmt=CMSampleBufferGetFormatDescription(buffer),
          let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(fmt),
          asbd.pointee.mFormatID==kAudioFormatLinearPCM,
          (1...8).contains(asbd.pointee.mChannelsPerFrame),
          (8000...192000).contains(asbd.pointee.mSampleRate),
          let f=AVAudioFormat(streamDescription:asbd),
          let b=AVAudioPCMBuffer(pcmFormat:f,frameCapacity:AVAudioFrameCount(count)) else{return}
    b.frameLength=AVAudioFrameCount(count)
    guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer,at:0,frameCount:Int32(count),
                into:b.mutableAudioBufferList)==noErr else{return}
    append(b)
  }
  func append(_ source:AVAudioPCMBuffer) {
    if source.format.isEqual(pcm) {appendPCM(source);return}
    if resampler?.inputFormat.isEqual(source.format) != true {
      resampler=AVAudioConverter(from:source.format,to:pcm)
      resampler?.primeMethod = .none
      used=0
    }
    guard let resampler,source.format.sampleRate>=8000 else{return}
    let n=ceil(Double(source.frameLength)*pcm.sampleRate/source.format.sampleRate)+128
    guard n>0,n<110_000,
          let buf=AVAudioPCMBuffer(pcmFormat:pcm,frameCapacity:AVAudioFrameCount(n)) else{return}
    var given=false
    var err:NSError?
    let status=resampler.convert(to:buf,error:&err) { _,s in
      if given {s.pointee = .noDataNow;return nil}
      given=true;s.pointee = .haveData;return source
    }
    guard status != .error,err==nil else{resampler.reset();used=0;return}
    if buf.frameLength>0 {appendPCM(buf)}
  }
  private func appendPCM(_ b:AVAudioPCMBuffer) {
    guard let src=b.floatChannelData,let dst=pending.floatChannelData else{return}
    var cursor=0
    while cursor<Int(b.frameLength) {
      let n=min(Int(SoundFormat.frames)-used,Int(b.frameLength)-cursor)
      for channel in 0..<Int(pcm.channelCount) {
        memcpy(dst[channel]+used,src[channel]+cursor,n*MemoryLayout<Float>.stride)
      }
      used+=n;cursor+=n
      if used==Int(SoundFormat.frames) {
        pending.frameLength=SoundFormat.frames
        encode()
        used=0
      }
    }
  }
  private func encode() {
    // Suppress a silent desktop. Send the tail of a real sound so the
    // codec can finish it. The voice channel follows the reader exactly.
    if pcm.channelCount==2 {
      if SoundFormat.peak(pending)<0.000015 {
        guard quiet>0 else{return}
        quiet-=1
      } else {quiet=4}
    }
    output.packetCount=0
    output.byteLength=0
    var supplied=false
    var error:NSError?
    let state=converter.convert(to:output,error:&error) { [pending] _,status in
      if supplied {status.pointee = .noDataNow;return nil}
      supplied=true;status.pointee = .haveData;return pending
    }
    if state == .error || error != nil {converter.reset();return}
    let count=Int(output.byteLength)
    guard output.packetCount==1,count>0,count<=1276 else{return}
    send(Data(bytes:output.data,count:count))
  }
}

final class SoundDecoder {
  private let decoder: AVAudioConverter
  private let encoded: AVAudioCompressedBuffer
  private let pcm: AVAudioFormat

  init?(channels:UInt32) {
    guard let format=SoundFormat.pcm(channels),let opus=SoundFormat.opus(channels),
          let dec=AVAudioConverter(from:opus,to:format) else{return nil}
    pcm=format;decoder=dec
    dec.primeMethod = .none
    encoded=AVAudioCompressedBuffer(format:opus,packetCapacity:1,maximumPacketSize:1276)
  }
  func decode(_ bytes:Data)->AVAudioPCMBuffer? {
    guard !bytes.isEmpty,bytes.count<=1276,
          let output=AVAudioPCMBuffer(pcmFormat:pcm,frameCapacity:SoundFormat.frames)
          else{return nil}
    bytes.copyBytes(to:encoded.data.assumingMemoryBound(to:UInt8.self),count:bytes.count)
    encoded.byteLength=UInt32(bytes.count)
    encoded.packetCount=1
    encoded.packetDescriptions?.pointee=AudioStreamPacketDescription(mStartOffset:0,
      mVariableFramesInPacket:SoundFormat.frames,mDataByteSize:UInt32(bytes.count))
    var given=false
    var error:NSError?
    let status=decoder.convert(to:output,error:&error) { [encoded] _,s in
      if given {s.pointee = .noDataNow;return nil}
      given=true;s.pointee = .haveData;return encoded
    }
    // Apple's Opus decoder removes its priming samples on the first
    // packet. Keep the remaining audio, especially short initial plosives.
    guard error==nil,status != .error,output.frameLength>0,
          output.frameLength<=SoundFormat.frames else{
      decoder.reset();return nil
    }
    return output
  }
}
