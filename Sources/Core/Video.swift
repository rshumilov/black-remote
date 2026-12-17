import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum Codec: UInt8 {
  case h264 = 1
  case hevc = 2
  var type: CMVideoCodecType { self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264 }
  static var preferred: Codec {
    Bundle.main.object(forInfoDictionaryKey: "PreferredCodec") as? String == "hevc" ? .hevc : .h264
  }
}
struct Picture {
  var codec: Codec, epoch: UInt64, id: UInt64
  var params: [Data], payload: Data
  // Monotonic host times are mandatory on the wire. Locally encoded
  // samples can still have no send time before transport admission.
  var captureTime: Double = 0, sendTime: Double = 0
  // A zero parent means an IDR or a strictly ordered, single-path stream.
  // Long-term reference tokens are encoder-private and never serialized.
  var parent: UInt64 = 0, disposable = false, recovery = false
  // Only negotiated clients accept this HEVC companion format. Its sole
  // source is the codec parent, never an earlier disposable update.
  private(set) var isRegion = false
  // Optional slices of an independent regional IDR on ordinary, required
  // HEVC pictures. They have no effect on the desktop's sample payload.
  var regionSeed:Data?
  // The most recent accepted command preceding capture. Only an ordinal
  // crosses the wire. It may bypass playout, never authorize user input.
  var afterInput: UInt64 = 0
  var referenceToken: NSNumber?
  var intra: Bool { !params.isEmpty }
  var data: Data {
    var v = Data(capacity: payload.count + 256)
    v.append(codec.rawValue | (isRegion ? 0x80 : regionSeed != nil ? 0x40 : 0))
    v.put(epoch)
    v.put(id)
    let timed = captureTime > 0 && sendTime >= captureTime
    var flags = UInt8(params.count)
    if timed { flags |= 0x80 }
    if parent != 0 { flags |= 0x40 }
    if disposable { flags |= 0x20 }
    if recovery { flags |= 0x10 }
    if afterInput != 0 { flags |= 0x08 }
    v.append(flags)
    if timed {
      v.put(UInt64(captureTime * 1_000_000))
      v.put(UInt64(sendTime * 1_000_000))
    }
    if parent != 0 { v.put(parent) }
    if afterInput != 0 { v.put(afterInput) }
    if let fragment=regionSeed {v.put(UInt32(fragment.count));v.append(fragment)}
    for s in params {
      v.put(UInt32(s.count))
      v.append(s)
    }
    v.append(payload)
    return v
  }
  init?(region bytes: Data, epoch: UInt64, id: UInt64, parent: UInt64) {
    guard epoch>0, parent>0, parent<id,(24...98_304).contains(bytes.count) else {return nil}
    codec = .hevc
    self.epoch=epoch;self.id=id;self.parent=parent
    isRegion=true;disposable=true;payload=bytes;params=[]
  }
  init?(_ data: Data) {
    guard data.count > 18 else {return nil}
    let tag=data[data.startIndex]
    let region=tag == 0x82
    let seeded=tag==0x42
    guard let c = Codec(rawValue:region || seeded ? tag & 0x3f : tag) else {return nil}
    let flag = data[data.startIndex+17]
    let count = flag & 0x07
    guard count <= 4 else {return nil}
    codec = c
    epoch = data.number(1)
    id = data.number(9)
    var i = 18
    if flag & 0x80 != 0 {
      guard data.count > 34 else { return nil }
      captureTime = Double(data.number(18) as UInt64) / 1_000_000
      sendTime = Double(data.number(26) as UInt64) / 1_000_000
      guard captureTime > 0, sendTime >= captureTime else {return nil}
      i += 16
    }
    if flag & 0x40 != 0 {
      guard i + 8 < data.count, count == 0 else { return nil }
      parent = data.number(i)
      guard parent > 0, parent < id else { return nil }
      i += 8
    }
    if region {
      guard epoch>0, parent>0, flag&0x30 == 0x20 else {return nil}
      isRegion=true
    }
    if flag & 0x08 != 0 {
      guard i + 8 < data.count else { return nil }
      afterInput = data.number(i)
      guard afterInput > 0 else { return nil }
      i += 8
    }
    disposable = flag & 0x20 != 0
    recovery = flag & 0x10 != 0
    if seeded {
      guard !disposable,!recovery,count==0,parent>0,i+4<data.count else{return nil}
      let length=Int(data.number(i) as UInt32)
      i+=4
      guard (17...32768).contains(length),i+length<data.count else{return nil}
      regionSeed=data.dropFirst(i).prefix(length)
      i+=length
    }
    guard (!disposable && !recovery) || (parent > 0 && disposable != recovery) else { return nil }
    params = []
    for _ in 0..<count {
      guard i + 4 <= data.count else { return nil }
      let n = Int(data.number(i) as UInt32)
      i += 4
      guard n > 0, n < 65536, i + n <= data.count else { return nil }
      params.append(data.subdata(in: (data.startIndex+i)..<(data.startIndex+i+n)))
      i += n
    }
    guard i < data.count, !region || (24...98_304).contains(data.count-i) else { return nil }
    payload = data[(data.startIndex+i)...]
  }
  init?(_ sample: CMSampleBuffer, codec c: Codec, epoch e: UInt64, id n: UInt64) {
    guard let block = sample.dataBuffer, let f = sample.formatDescription else { return nil }
    codec = c
    epoch = e
    id = n
    params = []
    let a =
      CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
    referenceToken = a?.first?[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken as String] as? NSNumber
    disposable = c == .hevc && a?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool == true
      && a?.first?[kCMSampleAttachmentKey_IsDependedOnByOthers as String] as? Bool == false
    if a?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true {
      for i in 0..<(c == .hevc ? 3 : 2) {
        var ptr: UnsafePointer<UInt8>?
        var length = 0
        let s =
          c == .hevc
          ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            f, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &length,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
          : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            f, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &length,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard s == 0, let ptr else { return nil }
        params.append(Data(bytes: ptr, count: length))
      }
    }
    let size = CMBlockBufferGetDataLength(block)
    guard size > 0 else { return nil }
    var data = Data(count: size)
    guard
      data.withUnsafeMutableBytes({
        CMBlockBufferCopyDataBytes(
          block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
      }) == 0
    else { return nil }
    payload = data
  }
  func format() -> CMVideoFormatDescription? {
    Self.format(codec:codec,params:params)
  }
  static func validHEVCSetup(_ params:[Data])->Bool {
    guard params.count==3 else{return false}
    var count=0
    for (i,nal) in params.enumerated() {
      guard (3...1024).contains(nal.count),count<=1024-nal.count else{return false}
      count+=nal.count
      let j=nal.startIndex
      // VPS, SPS, PPS in layer zero. These are parameter sets, not VCL.
      guard nal[j]==UInt8((32+i)<<1),nal[j+1]==1 else{return false}
    }
    return true
  }
  static func format(codec:Codec,params:[Data])->CMVideoFormatDescription? {
    guard params.count == (codec == .hevc ? 3 : 2) else { return nil }
    let storage = params.map { $0 as NSData }
    let ptrs = storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
    let sizes = storage.map { $0.length }
    var format: CMFormatDescription?
    let result = withExtendedLifetime(storage) {
      codec == .hevc
        ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
          allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
          formatDescriptionOut: &format)
        : CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil, parameterSetCount: ptrs.count, parameterSetPointers: ptrs,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
    }
    guard result == 0, let format else { return nil }
    let size = CMVideoFormatDescriptionGetDimensions(format)
    guard (2...4096).contains(size.width), (2...4096).contains(size.height) else { return nil }
    return format
  }
}
struct VTError: Error {
  let code: OSStatus
  init(_ code: OSStatus) { self.code = code }
}
func checkVT(_ status: OSStatus) throws { if status != 0 { throw VTError(status) } }
final class Encoder {
  let session: VTCompressionSession, codec: Codec
  var lastRate = 0
  private var tick:Int64=0
  private var nominalFPS=60
  private var quantizer:FrameQuantizer?
  var explicitQP:Bool {quantizer != nil}
  // A reused low-latency encoder can accept a much higher average bitrate
  // yet retain the old quantization and drop cadence. Track actual overrides.
  private(set) var usedFrameBudget=false
  private(set) var lowLatency=false
  private(set) var layered = false, longTerm = false
  init(_ codec: Codec, _ width: Int, _ height: Int, _ rate: Int, fps:Int=60,
       datagrams: Bool = false) throws {
    self.codec = codec
    var session: VTCompressionSession?
    var spec: [CFString: Any] = [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
    ]
    nominalFPS=fps
    spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
    func create() -> OSStatus {
      VTCompressionSessionCreate(
        allocator: nil, width: Int32(width), height: Int32(height), codecType: codec.type,
        encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
        compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
        compressionSessionOut: &session)
    }
    var status=create()
    if status != noErr && codec == .hevc {
      spec.removeValue(forKey:kVTVideoEncoderSpecification_EnableLowLatencyRateControl)
      status=create()
    }
    try checkVT(status)
    self.session = session!
    lowLatency = spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] != nil
    let options: [CFString: Any] = [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      kVTCompressionPropertyKey_ExpectedFrameRate: fps,
      kVTCompressionPropertyKey_MaxFrameDelayCount: 1,
      kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
    // The sender explicitly requests a new reference on start,
      // resize, resume and decoder recovery. A fixed 1,800-frame GOP used to
      // cause a large, visible burst every 30 s even on a clean connection.
      kVTCompressionPropertyKey_MaxKeyFrameInterval: Int32.max,
      kVTCompressionPropertyKey_AverageBitRate: rate,
      kVTCompressionPropertyKey_ProfileLevel: codec == .h264
        ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel,
    ]
    try checkVT(VTSessionSetProperties(self.session, propertyDictionary: options as CFDictionary))
    // ScreenCaptureKit delivers SDR sRGB video-range NV12 with the 709
    // matrix. Signal the same interpretation in each codec parameter set.
    _ = VTSessionSetProperty(self.session,key:kVTCompressionPropertyKey_YCbCrMatrix,
                             value:kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    _ = VTSessionSetProperty(self.session,key:kVTCompressionPropertyKey_ColorPrimaries,
                             value:kCVImageBufferColorPrimaries_ITU_R_709_2)
    _ = VTSessionSetProperty(self.session,key:kVTCompressionPropertyKey_TransferFunction,
                             value:kCVImageBufferTransferFunction_sRGB)
    if datagrams && codec == .hevc && lowLatency {
      layered = VTSessionSetProperty(self.session,key:kVTCompressionPropertyKey_BaseLayerFrameRateFraction,
                                     value:NSNumber(value:0.5)) == noErr
      longTerm = VTSessionSetProperty(self.session,key:kVTCompressionPropertyKey_EnableLTR,
                                      value:kCFBooleanTrue) == noErr
    }
    try checkVT(VTCompressionSessionPrepareToEncodeFrames(self.session))
    // A native session prepared on fast Wi-Fi may be reused as the
    // dormant reference after a handover. Only the constrained path
    // supplies a per-frame override, regardless of its original rate.
    if codec == .hevc && lowLatency {
      var supported:CFTypeRef?
      let status=withUnsafeMutablePointer(to:&supported) { p in
        VTSessionCopyProperty(self.session,key:kVTCompressionPropertyKey_SupportsBaseFrameQP,
                              allocator:nil,valueOut:UnsafeMutableRawPointer(p))
      }
      if status==noErr,(supported as? Bool)==true {
        quantizer=FrameQuantizer(width*height,rate,fps)
      }
    }
    lastRate = rate
  }
  // A blocked setup from a previous epoch must not prevent a reconnect.
  // Limit parallelism and cancel obsolete requests before they start.
  static let creation:OperationQueue = {
    let queue=OperationQueue()
    queue.name="blackremote.encoder.create"
    queue.qualityOfService = .userInitiated
    queue.maxConcurrentOperationCount=2
    return queue
  }()
  static let setupQueue=DispatchQueue(label:"blackremote.encoder.release",qos:.userInitiated)
  deinit {
    let retired=session
    Self.setupQueue.async {VTCompressionSessionInvalidate(retired)}
  }
  func submit(
    _ buffer: CVPixelBuffer, epoch: UInt64, id: UInt64, key: Bool, rate: Int, fps:Int=60, lean:Bool=false, bridge:Bool=false, stillQP:Int?=nil,
    acknowledged: NSNumber? = nil, refresh: Bool = false, callback: @escaping (Picture?) -> Void
  ) {
    if fps != nominalFPS, fps>0, fps<=60 {
      if VTSessionSetProperty(session,key:kVTCompressionPropertyKey_ExpectedFrameRate,
                              value:NSNumber(value:fps)) == noErr {
        nominalFPS=fps
      }
    }
    if rate != lastRate {
      if VTSessionSetProperty(
        session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: rate)) == 0
      {
        lastRate = rate
      }
    }
    var props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    let feedback=quantizer
    if feedback != nil && (stillQP != nil || bridge || lean) {usedFrameBudget=true}
    if let stillQP, feedback != nil {
      var options:[CFString:Any]=[kVTEncodeFrameOptionKey_BaseFrameQP:stillQP]
      if key {options[kVTEncodeFrameOptionKey_ForceKeyFrame]=true}
      props=options as CFDictionary
    } else if bridge && feedback != nil {
      props=[kVTEncodeFrameOptionKey_BaseFrameQP:46] as CFDictionary
    } else if lean,let qp=feedback?.request(key,rate,fps,refined:false) {
      var dict:[CFString:Any]=[kVTEncodeFrameOptionKey_BaseFrameQP:qp]
      if key {dict[kVTEncodeFrameOptionKey_ForceKeyFrame]=true}
      props = dict as CFDictionary
    }
    if !key, longTerm, let acknowledged {
      var dict = (props as? [CFString:Any]) ?? [:]
      dict[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = [acknowledged]
      if refresh { dict[kVTEncodeFrameOptionKey_ForceLTRRefresh] = true }
      props = dict as CFDictionary
    }
    let c = codec, canSkip = layered
    // VideoToolbox uses the PTS interval for rate control. Waiting for an
    // ACK, a static screen or a path change must not buy the next P-frame
    // hundreds of milliseconds of bandwidth. The wire carries real time.
    let delta=Int64((60_000.0/Double(nominalFPS)).rounded())
    tick += delta
    let r = VTCompressionSessionEncodeFrame(
      session, imageBuffer: buffer,
      presentationTimeStamp: CMTime(value:tick,timescale:60_000),
      duration: CMTime(value:delta,timescale:60_000), frameProperties: props, infoFlagsOut: nil
    ) { s, _, sample in
      guard s == 0, let sample else {
        callback(nil)
        return
      }
      var frame=Picture(sample, codec: c, epoch: epoch, id: id)
      if !canSkip { frame?.disposable = false }
      if lean,!bridge,stillQP==nil,let frame,!frame.intra {feedback?.feedback(frame.payload.count,rate,fps)}
      callback(frame)
    }
    if r != 0 { callback(nil) }
  }
}
final class Decoder {
  private var session: VTDecompressionSession?, format: CMVideoFormatDescription?
  private var epoch: UInt64 = 0
  private var primed:[Data]?
  func reset() {
    if let session {
      VTDecompressionSessionWaitForAsynchronousFrames(session)
      VTDecompressionSessionInvalidate(session)
    }
    session = nil
    format = nil
    primed = nil
  }
  deinit { reset() }
  func finishSubmittedFrames() {
    if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
  }
  // This creates only a VT session. It does not submit a sample, provide an
  // image, grant an input credit or create a reference for region pictures.
  func prepareHEVC(_ params:[Data],epoch e:UInt64)->Bool {
    guard e>0,session==nil,format==nil,Picture.validHEVCSetup(params),
          let desc=Picture.format(codec:.hevc,params:params) else{return false}
    let size=CMVideoFormatDescriptionGetDimensions(desc)
    guard (size.width|size.height)&1==0,open(desc) else{return false}
    epoch=e
    primed=params
    return true
  }
  private func open(_ desc:CMVideoFormatDescription)->Bool {
    let spec=[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder:true] as CFDictionary
    let attrs:[CFString:Any]=[
      kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferMetalCompatibilityKey:true,
      kCVPixelBufferIOSurfacePropertiesKey:[:] as NSDictionary
    ]
    guard VTDecompressionSessionCreate(
      allocator:nil,formatDescription:desc,decoderSpecification:spec,
      imageBufferAttributes:attrs as CFDictionary,outputCallback:nil,
      decompressionSessionOut:&session)==0,let session else {
        reset()
        return false
    }
    format=desc
    VTSessionSetProperty(session,key:kVTDecompressionPropertyKey_RealTime,value:kCFBooleanTrue)
    return true
  }
  func decode(_ pic: Picture, completion: @escaping (CVPixelBuffer?) -> Void) {
    guard !pic.isRegion else { completion(nil);return }
    if let expected=primed {
      primed=nil
      if !pic.intra || epoch != pic.epoch || pic.codec != .hevc || pic.params != expected {
        reset()
      }
    }
    if epoch != pic.epoch {
      reset()
      epoch = pic.epoch
    }
    if pic.intra {
      guard let desc = pic.format() else {
        completion(nil)
        return
      }
      if format == nil || !CMFormatDescriptionEqual(desc, otherFormatDescription: format!) {
        reset()
        guard open(desc) else{completion(nil);return}
      }
    }
    guard let session, let format else {
      completion(nil)
      return
    }
    let n = pic.payload.count
    var block: CMBlockBuffer?
    var sample: CMSampleBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: n, blockAllocator: kCFAllocatorDefault,
        customBlockSource: nil, offsetToData: 0, dataLength: n, flags: 0, blockBufferOut: &block)
        == 0, let block,
      pic.payload.withUnsafeBytes({
        CMBlockBufferReplaceDataBytes(
          with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: n)
      }) == 0,
      CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
        sampleSizeArray: [n], sampleBufferOut: &sample) == 0, let sample
    else {
      completion(nil)
      return
    }
    let r = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
    ) { s, _, b, _, _ in completion(s == 0 ? b : nil) }
    if r != 0 { completion(nil) }
  }
}
