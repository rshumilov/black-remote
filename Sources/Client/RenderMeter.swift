import Foundation
import QuartzCore

// Opt-in. Join GPU completion and compositor feedback by serial, including
// redraws of a previously delivered frame. Either callback can arrive first.
// A sample never owns a command buffer, pixel buffer, layer or drawable.
final class RenderMeter {
  static let shared = CommandLine.arguments.contains("--stream-statistics") ? RenderMeter() : nil
  private let output: FileHandle
  private let io = DispatchQueue(label: "remote.surface.meter", qos: .utility)
  private var serial: UInt64 = 0
  private let start = CACurrentMediaTime()
  private init?() {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("BlackRemote-\(getpid())-render.csv")
    let fd = open(url.path,O_WRONLY|O_CREAT|O_CLOEXEC|O_EXCL|O_NOFOLLOW,0o600)
    guard fd >= 0 else { return nil }
    output = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    let head = "serial,epoch,id,latest,kind,mode,interactive,flags,hz,depth,count,request,submitted,event,callback,gpu_start,gpu_end,presented,placed_x,placed_y,wanted_x,wanted_y,deadline,target\n"
    do { try output.write(contentsOf:Data(head.utf8)) } catch { return nil }
  }

  struct Sample {
    let meter: RenderMeter
    let serial,epoch,id,latest: UInt64
    let kind,mode,interactive,flags,hz,depth,count: Int
    let request,submitted: Double
    let origin:SIMD4<Double>
    let deadline,target:Double
    func record(gpuStart:Double=0,gpuEnd:Double=0,presented:Double?=nil) {
      let callback = CACurrentMediaTime()
      meter.io.async {
        let a = "\(serial),\(epoch),\(id),\(latest),\(kind),\(mode),\(interactive),\(flags),\(hz),\(depth),\(count),"
        let b = "\(request),\(submitted),\(presented == nil ? 0:1),\(callback),\(gpuStart),\(gpuEnd),\(presented ?? 0)"
        let c = ",\(origin.x),\(origin.y),\(origin.z),\(origin.w),\(deadline),\(target)\n"
        try? meter.output.write(contentsOf:Data((a+b+c).utf8))
      }
    }
  }
  // kind: regular, scroll, drag, refraction. mode: scheduled, direct, timed, display link.
  // flags: display sync, opaque, transaction presentation, drag clock, fade.
  func sample(epoch:UInt64,id:UInt64,latest:UInt64,kind:Int,mode:Int,interactive:Bool,
              layer:CAMetalLayer,pointer:Bool,reveal:Bool,hz:Int,depth:Int,
              request:Double,submitted:Double,origin:SIMD4<Double>?=nil,
              deadline:Double=0,target:Double=0,livePointer:Bool=false) -> Sample? {
    guard serial < 240000, submitted-start < 3600 else { return nil }
    serial += 1
    var flags = layer.displaySyncEnabled ? 1 : 0
    if layer.isOpaque { flags |= 2 }
    if layer.presentsWithTransaction { flags |= 4 }
    if pointer { flags |= 8 }
    if reveal { flags |= 16 }
    if livePointer {flags |= 32}
    return Sample(meter:self,serial:serial,epoch:epoch,id:id,latest:latest,kind:kind,mode:mode,
                  interactive:interactive ? 1:0,flags:flags,hz:hz,depth:depth,
                  count:layer.maximumDrawableCount,request:request,submitted:submitted,
                  origin:origin ?? .zero,deadline:deadline,target:target)
  }
}
