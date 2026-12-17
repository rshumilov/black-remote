import AppKit
import Darwin
#if !DISPLAY_KEEPER
import ScreenCaptureKit
#endif

struct Monitor: Codable, Equatable {
  let id: CGDirectDisplayID, master: CGDirectDisplayID, mode: Int32
  let x: Int32, y: Int32, w: Int, h: Int, pixels: Int
  let main: Bool
}
struct Layout {
  static func rank(width: Int, height: Int, pixels: Int, refresh: Double, target: Desktop) -> Double
  {
    let shape = abs(log((Double(width) / Double(height)) / (Double(target.w) / Double(target.h))))
    let size = abs(log(Double(width) / target.points.width))
    return 10 * shape + size + (pixels < target.w ? 0.22 : 0) + (pixels < width * 2 ? 2 : 0)
      + (refresh > 0 && refresh < 59 ? 1 : 0)
  }
  static func modes(_ id: CGDirectDisplayID) -> [CGDisplayMode] {
    CGDisplayCopyAllDisplayModes(
      id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]
      ?? []
  }
  static func best(_ id: CGDirectDisplayID, _ target: Desktop) -> CGDisplayMode? {
    func score(_ m: CGDisplayMode) -> Double {
      rank(
        width: m.width, height: m.height, pixels: m.pixelWidth, refresh: m.refreshRate,
        target: target)
    }
    return modes(id).filter { $0.isUsableForDesktopGUI() && $0.width > 0 && $0.height > 0 }.min {
      score($0) < score($1)
    }
  }
  static func read() -> [Monitor] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var n: UInt32 = 0
    guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { return [] }
    return ids.prefix(Int(n)).sorted().compactMap { id in
      guard let mode = CGDisplayCopyDisplayMode(id) else { return nil }
      let o = CGDisplayBounds(id).origin
      return Monitor(
        id: id, master: CGDisplayMirrorsDisplay(id), mode: mode.ioDisplayModeID, x: Int32(o.x),
        y: Int32(o.y), w: mode.width, h: mode.height, pixels: mode.pixelWidth,
        main: CGDisplayIsMain(id) != 0)
    }
  }
}
enum DisplayFault: Error { case unsupported, commit, restore }
protocol Topology {
  func snapshot() -> [Monitor]
  func mirror(_ screens: [Monitor], target: Desktop) throws
  func restore(_ screens: [Monitor]) throws
}
final class QuartzTopology: Topology {
  // A mirrored monitor can stop advertising the original mode until the mirror
  // is removed. Retain its exact mode object for the whole temporary lease.
  private var originals: [CGDirectDisplayID: CGDisplayMode] = [:]
  func snapshot() -> [Monitor] { Layout.read() }
  func transaction(_ change: (CGDisplayConfigRef) throws -> Void) throws {
    var ref: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&ref) == .success, let ref else { throw DisplayFault.commit }
    do { try change(ref) } catch {
      CGCancelDisplayConfiguration(ref)
      throw error
    }
    // kCGConfigureForAppOnly is zero. WindowServer also drops the change on process exit.
    guard CGCompleteDisplayConfiguration(ref, CGConfigureOption(rawValue: 0)) == .success else {
      throw DisplayFault.commit
    }
  }
  func mirror(_ screens: [Monitor], target: Desktop) throws {
    guard let main = screens.first(where: { $0.main }), let mode = Layout.best(main.id, target)
    else { throw DisplayFault.unsupported }
    originals.removeAll()
    for screen in screens {
      guard let current = CGDisplayCopyDisplayMode(screen.id),
        current.ioDisplayModeID == screen.mode,
        current.width == screen.w, current.height == screen.h, current.pixelWidth == screen.pixels
      else {
        throw DisplayFault.unsupported
      }
      originals[screen.id] = current
    }
    guard snapshot() == screens else { throw DisplayFault.unsupported }
    try transaction { cfg in
      guard CGConfigureDisplayWithDisplayMode(cfg, main.id, mode, nil) == .success else {
        throw DisplayFault.commit
      }
      for s in screens where !s.main {
        guard CGConfigureDisplayMirrorOfDisplay(cfg, s.id, main.id) == .success else {
          throw DisplayFault.commit
        }
      }
    }
    // Quartz may publish the new layout a few turns after committing. This
    // runs exclusively on the display worker and never blocks the event tap.
    for attempt in 0...8 {
      if CGMainDisplayID() == main.id,
        screens.allSatisfy({ $0.main || CGDisplayMirrorsDisplay($0.id) == main.id })
      {
        return
      }
      if attempt < 8 { Thread.sleep(forTimeInterval: 0.025) }
    }
    throw DisplayFault.unsupported
  }
  func restore(_ screens: [Monitor]) throws {
    guard Set(snapshot().map { $0.id }) == Set(screens.map { $0.id }) else {
      throw DisplayFault.restore
    }
    try transaction { cfg in
      for s in screens where !s.main {
        guard CGConfigureDisplayMirrorOfDisplay(cfg, s.id, kCGNullDirectDisplay) == .success else {
          throw DisplayFault.restore
        }
      }
      for s in screens.sorted(by: { $0.main && !$1.main }) {
        guard
          let mode = originals[s.id]
            ?? Layout.modes(s.id).first(where: {
              $0.ioDisplayModeID == s.mode && $0.width == s.w && $0.height == s.h
                && $0.pixelWidth == s.pixels
            }),
          CGConfigureDisplayWithDisplayMode(cfg, s.id, mode, nil) == .success,
          CGConfigureDisplayOrigin(cfg, s.id, s.x, s.y) == .success
        else { throw DisplayFault.restore }
      }
    }
    for _ in 0..<8 {
      if snapshot() == screens {
        originals.removeAll()
        return
      }
      Thread.sleep(forTimeInterval: 0.025)
    }
  }
}
protocol DisplayHolding: AnyObject {
  var held: Bool { get }
  func acquire(_ d: Desktop) throws
  @discardableResult func release() -> Bool
}
final class DisplayLease: DisplayHolding {
  var held: Bool { original != nil }
  let api: Topology
  private(set) var original: [Monitor]?
  init(_ api: Topology = QuartzTopology()) { self.api = api }
  func acquire(_ d: Desktop) throws { try acquire(d, expecting: nil) }
  func acquire(_ d: Desktop, expecting originalLayout: [Monitor]?) throws {
    let s = api.snapshot()
    guard originalLayout == nil || originalLayout == s, original == nil, d.valid, (1...2).contains(s.count), s.filter({ $0.main }).count == 1,
      s.allSatisfy({ $0.master == 0 })
    else { throw DisplayFault.unsupported }
    original = s
    do { try api.mirror(s, target: d) } catch {
      _ = release()
      throw error
    }
  }
  @discardableResult func release() -> Bool {
    guard let s = original else { return true }
    for _ in 0..<2 {
      let current = api.snapshot()
      if current == s { break }
      // Another app may have created a virtual monitor during the handoff.
      // Never write modes or origins against a different set of displays.
      guard Set(current.map { $0.id }) == Set(s.map { $0.id }) else { return false }
      try? api.restore(s)
    }
    guard api.snapshot() == s else { return false }
    original = nil
    return true
  }
  deinit { release() }
}

// Only the two pipe endpoints know this ephemeral request. No desktop
// contents, session credentials, events or long-lived settings are involved.
private struct DisplayOrder: Codable {
  let original: [Monitor]
  let target: Desktop
}

#if DISPLAY_KEEPER
// The temporary Quartz configuration belongs to this one process. Closing
// its input, including a parent crash, always relinquishes that configuration.
// This executable does not launch NSApplication, listen on a socket, or use TCC.
@main enum DisplayKeeper {
  #if BR_DISPLAY_WHITE
  private static let ownerID = "org.blackremote.community.client"
  #else
  private static let ownerID = "org.blackremote.community.host"
  #endif
  private static func pipe(_ fd: Int32) -> Bool {
    var info = stat()
    return fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO
  }
  static func main() {
    guard CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--layout",
          pipe(STDIN_FILENO), pipe(STDOUT_FILENO), getppid() > 1,
          let parent = NSRunningApplication(processIdentifier: getppid()),
          parent.bundleIdentifier == ownerID,
          let host = parent.bundleURL?.appendingPathComponent("Contents/Helpers/BlackRemoteDisplay"),
          host.resolvingSymlinksInPath().path ==
            URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    else { return }
    _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
    guard let line = readLine(), line.utf8.count < 2048,
          let job = try? JSONDecoder().decode(DisplayOrder.self, from: Data(line.utf8)),
          job.original == Layout.read(), job.target.valid, getppid() == parent.processIdentifier
    else { return }
    let lease = DisplayLease()
    do {
      try lease.acquire(job.target, expecting: job.original)
      guard getppid() == parent.processIdentifier else { _ = lease.release(); return }
      try FileHandle.standardOutput.write(contentsOf: Data([1]))
      // EOF and an explicit close are equivalent. If a monitor was replaced,
      // release() refuses to substitute an unrelated screen for the original.
      _ = readLine()
      _ = lease.release()
    } catch {
      _ = lease.release()
    }
  }
}
#else
// No display work takes place on the event-tap thread. Bound every pipe
// wait so a wedged or departed display process cannot pin the next owner.
final class ScopedDisplays: DisplayHolding {
  private var child: Process?
  var onExit: (() -> Void)?
  private var sender: FileHandle?
  private var original: [Monitor]?
  private var approved = Set<CGDirectDisplayID>()
  private var approvedMain: CGDirectDisplayID?
  var held: Bool { child?.isRunning == true && original != nil }

  func approve(_ layout: [Monitor]) {
    guard child == nil else { return }
    approved.removeAll()
    approvedMain = nil
    guard (1...2).contains(layout.count), let main = layout.first(where: { $0.main }),
          layout.allSatisfy({ $0.master == 0 }), CGDisplayIsBuiltin(main.id) != 0 else { return }
    approved = Set(layout.map { $0.id })
    approvedMain = main.id
  }
  func matches(_ layout: [Monitor]) -> Bool {
    guard held, let original, let main = approvedMain, CGMainDisplayID() == main,
          original.map({ $0.id }) == layout.map({ $0.id }) else { return false }
    return layout.allSatisfy { $0.id == main ? $0.main && $0.master == 0 : $0.master == main }
  }
  func acquire(_ d: Desktop) throws {
    let screens = Layout.read()
    // If the initial observation took place during a foreign transition,
    // wait for the regular desktop and a new explicit connection attempt.
    if approvedMain == nil { approve(screens) }
    guard child == nil, d.valid, let main = approvedMain, CGMainDisplayID() == main,
          screens.contains(where: { $0.main && $0.id == main }),
          screens.allSatisfy({ approved.contains($0.id) && $0.master == 0 })
    else { throw DisplayFault.unsupported }
    let proc = Process()
    let stdin = Pipe(), stdout = Pipe()
    proc.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/BlackRemoteDisplay")
    proc.arguments = ["--layout"]
    proc.standardInput = stdin
    proc.standardOutput = stdout
    proc.standardError = FileHandle.nullDevice
    let writer = stdin.fileHandleForWriting, reader = stdout.fileHandleForReading
    _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
    let order = try JSONEncoder().encode(DisplayOrder(original:screens, target:d))
    let notify = onExit
    proc.terminationHandler = { _ in
      DispatchQueue.main.async { notify?() }
    }
    try proc.run()
    child = proc
    original = screens
    sender = writer
    do {
      try writer.write(contentsOf: order + Data([10]))
      let limit = now()+3.5
      var wait = pollfd(fd: reader.fileDescriptor, events:Int16(POLLIN), revents:0)
      while Darwin.poll(&wait, 1, Int32(max(1, (limit-now())*1000))) < 0 {
        if errno != EINTR || now() >= limit { throw DisplayFault.commit }
      }
      guard wait.revents & Int16(POLLIN) != 0,
            try reader.read(upToCount: 1) == Data([1]), matches(Layout.read())
      else { throw DisplayFault.commit }
    } catch {
      _ = release()
      throw error
    }
  }
  @discardableResult func release() -> Bool {
    guard let process = child else { return true }
    let baseline = original
    sender?.closeFile()
    sender = nil
    child = nil
    original = nil
    let limit = now() + 1.8
    while process.isRunning && now() < limit { Thread.sleep(forTimeInterval: 0.012) }
    if process.isRunning {
      process.terminate()
      let final = now() + 0.35
      while process.isRunning && now() < final { Thread.sleep(forTimeInterval: 0.015) }
    }
    // A different display set belongs to macOS or the other application.
    // Never force the permanent configuration or reconfigure a replacement.
    guard !process.isRunning, let baseline else { return false }
    let until = now()+0.4
    repeat {
      let current = Layout.read()
      if current == baseline { return true }
      if current.map({$0.id}) != baseline.map({$0.id}) { return false }
      Thread.sleep(forTimeInterval:0.025)
    } while now()<until
    return false
  }
  deinit { _ = release() }
}
// ScreenCaptureKit reports redrawn and moved rectangles in surface pixels.
// They can include unchanged content and refer only to the last source
// sample. Never treat a missing rectangle as proof that pixels are equal.
enum ScreenDamage {
  static let maximum=48
  private static let rectType=String(cString:NSValue(rect:.zero).objCType)
  static func regions(_ attachment:Any?,width:Int,height:Int)->[CGRect] {
    guard width>0,height>0,let items=attachment as? NSArray,
          items.count>0,items.count<=1024 else {return []}
    let w=CGFloat(width),h=CGFloat(height)
    let surface=CGRect(x:0,y:0,width:w,height:h)
    var result=[CGRect]()
    result.reserveCapacity(min(maximum,items.count))
    for item in items {
      let box:CGRect
      if let value=item as? NSValue,String(cString:value.objCType)==rectType {
        box=value.rectValue
      } else if let dictionary=item as? NSDictionary,
                let rect=CGRect(dictionaryRepresentation:dictionary as CFDictionary) {
        box=rect
      } else {return []}
      guard box.origin.x.isFinite,box.origin.y.isFinite,
            box.width.isFinite,box.height.isFinite,box.width>0,box.height>0 else {continue}
      let visible=box.intersection(surface)
      guard !visible.isEmpty else {continue}
      if visible==surface {return [CGRect(x:0,y:0,width:1,height:1)]}
      let r=CGRect(x:visible.minX/w,y:visible.minY/h,width:visible.width/w,height:visible.height/h)
      if result.count<maximum {result.append(r)}
      else {result[maximum-1]=result[maximum-1].union(r)}
    }
    return result
  }
}

// ScreenCaptureKit can outpace both AppKit (during menu tracking) and
// the encoder. Bound retention to one sample, even when the UI is busy.
// A retired stream must not displace a fresh sample from its replacement.
final class CaptureSlot<Source: AnyObject, Sample> {
  private let lock = NSLock()
  private weak var source: Source?
  private var pending: Sample?
  private var scheduled = false

  func bind(_ current: Source?) {
    lock.lock()
    defer { lock.unlock() }
    source = current
    pending = nil
    // An already scheduled drain can service the replacement as well.
  }
  func offer(_ sample: Sample, from sender: Source) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard source === sender else { return false }
    pending = sample
    guard !scheduled else { return false }
    scheduled = true
    return true
  }
  func take() -> Sample? {
    lock.lock()
    defer { lock.unlock() }
    scheduled = false
    let sample = pending
    pending = nil
    return source == nil ? nil : sample
  }
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
  // Exclude the settings window and the light, never the complete
  // process. A native status menu is a separate, short-lived window.
  // Keep the display filter live so menus opened after setup are visible.
  static func desktopFilter(_ display: SCDisplay, hiding windows: [SCWindow]) -> SCContentFilter {
    let filter = SCContentFilter(display: display, excludingWindows: windows)
    filter.includeMenuBar = true
    return filter
  }
  static func privateWindows(_ windows: [SCWindow], ids: Set<CGWindowID>) -> [SCWindow] {
    var remaining = ids
    return windows.filter { window in
      window.owningApplication?.processID == getpid() && remaining.remove(window.windowID) != nil
    }
  }
  var protectedWindows: (() -> Set<CGWindowID>)?
  var entryMark: ((Int,UInt64) -> Void)?
  var missingExclusion: (() -> Void)?
  var soundFeed: ((UInt64)->DesktopFeed?)?
  private let captureQueue = DispatchQueue(label: "BlackRemote.capture", qos: .userInteractive)
  private let slot = CaptureSlot<SCStream, (CVPixelBuffer, Double, [CGRect])>()
  private var stream: SCStream?
  private(set) var displayTime=0.0
  private(set) var damage=[CGRect]()
  private static let secondsPerTick:Double = {
    var info=mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(info.numer)/Double(info.denom)*1e-9
  }()
  private var serial = 0
  var frame: ((CVPixelBuffer, UInt64) -> Void)?, failure: ((String) -> Void)?
  private var epoch: UInt64 = 0
  // Start ScreenCaptureKit's catalog connection during the display transaction.
  // The result contains only this process's catalog and is deliberately discarded.
  // The actual filter must include the new mode and the new light panel.
  func prepareCatalog() {
    SCShareableContent.getCurrentProcessShareableContent { _,_ in }
  }
  // The mode change can reach AppKit before the scoped display helper
  // acknowledges its transaction. Overlap catalog lookup only. No stream
  // is created and no sample is requested until the helper confirms.
  private struct Catalog {
    let display:SCDisplay
    let hidden:[SCWindow]
    let ids:Set<CGWindowID>
    let filter:SCContentFilter
  }
  private var prepared:(epoch:UInt64,layout:[Monitor],task:Task<Catalog?,Never>)?
  func prepareDisplay(_ layout:[Monitor], epoch e:UInt64) {
    guard stream==nil,prepared==nil,let display=layout.first(where:{$0.main}),
          display.master==0,layout.allSatisfy({$0.id==display.id || $0.master==display.id}) else {return}
    entryMark?(16,e)
    let ids=protectedWindows?() ?? []
    let inventory=Task(priority:.userInitiated) { ()->Catalog? in
      guard !Task.isCancelled,
            let content=try? await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true),
            let screen=content.displays.first(where:{$0.displayID==display.id}),
            screen.width==display.w,screen.height==display.h else {return nil}
      var hidden=Self.privateWindows(content.windows,ids:ids)
      if hidden.count != ids.count,!Task.isCancelled,
         let own=try? await SCShareableContent.currentProcess {
        hidden=Self.privateWindows(content.windows + own.windows,ids:ids)
      }
      guard !Task.isCancelled,hidden.count==ids.count else {return nil}
      return Catalog(display:screen,hidden:hidden,ids:ids,filter:Self.desktopFilter(screen,hiding:hidden))
    }
    prepared=(e,layout,inventory)
  }
  func start(_ d: Desktop, epoch e: UInt64, testWindow: CGWindowID? = nil) {
    entryMark?(3,e)
    let candidate=prepared
    prepared=nil
    if stream != nil { stop() }
    serial += 1
    let token = serial
    epoch = e
    Task { @MainActor [weak self] in
      guard let self, token == self.serial else { return }
      do {
        let filter: SCContentFilter
        if let testWindow {
          let own = try await SCShareableContent.currentProcess
          guard
            let win = own.windows.first(where: {
              $0.windowID == testWindow && $0.owningApplication?.processID == getpid()
            })
          else { throw DisplayFault.unsupported }
          filter = SCContentFilter(desktopIndependentWindow: win)
        } else if let candidate,candidate.epoch==e,
                  let cached=await candidate.task.value,self.serial==token,
                  CGMainDisplayID()==cached.display.displayID,Layout.read()==candidate.layout,
                  (self.protectedWindows?() ?? [])==cached.ids,
                  Self.privateWindows(cached.hidden,ids:cached.ids).count==cached.ids.count {
          self.entryMark?(17,e)
          self.entryMark?(4,e)
          filter=cached.filter
          self.entryMark?(5,e)
        } else {
          guard token==self.serial else {return}
          let content=try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly:true)
          guard token == self.serial else { return }
          self.entryMark?(4,e)
          guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
          else { throw DisplayFault.unsupported }
          guard token == self.serial else { return }
          let ids = self.protectedWindows?() ?? []
          var hidden = Self.privateWindows(content.windows, ids: ids)
          if hidden.count != ids.count {
            // AppKit can publish a panel after the global list was made.
            let own = try? await SCShareableContent.currentProcess
            guard token == self.serial else { return }
            hidden = Self.privateWindows(content.windows + (own?.windows ?? []), ids: ids)
          }
          if hidden.count != ids.count {
            // Never start with an unaccounted-for private window on screen.
            self.missingExclusion?()
            guard self.protectedWindows?().isEmpty != false else { throw DisplayFault.unsupported }
          }
          filter = Self.desktopFilter(display, hiding: hidden)
          self.entryMark?(5,e)
        }
        guard self.serial == token else { return }
        let config = SCStreamConfiguration()
        let (w, h) = d.qualitySize(1)
        config.width = w
        config.height = h
        config.queueDepth = 3
        // Select the freshest native sample on the 60 Hz encoder clock.
        // Throttling both ScreenCaptureKit and the sender loses near-vsync updates.
        config.minimumFrameInterval = .zero
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let audio = testWindow==nil ? self.soundFeed?(e):nil
        config.capturesAudio = audio != nil
        if audio != nil {
          config.excludesCurrentProcessAudio=true
          config.sampleRate=48_000
          config.channelCount=2
        }
        config.showsCursor = false
        config.captureResolution = .best
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.streamName = "Black Remote"
        // Preserve the complete desktop. Only absorb sub-pixel rounding for nearly equal aspects.
        let b = filter.contentRect
        if abs(b.width / b.height / (Double(w) / Double(h)) - 1) < 0.003 {
          config.preservesAspectRatio = false
        }
        // An unavailable audio endpoint must not strand the viewer.
        while token == self.serial {
          let s = SCStream(filter: filter, configuration: config, delegate: self)
          self.stream = s
          self.slot.bind(s)
          do {
            try s.addStreamOutput(self, type:.screen, sampleHandlerQueue:self.captureQueue)
            if let audio,config.capturesAudio {
              try s.addStreamOutput(audio,type:.audio,sampleHandlerQueue:audio.queue)
            }
            try await s.startCapture()
            if token == self.serial { self.entryMark?(6,e) }
            else { try? await s.stopCapture() }
            break
          } catch {
            guard token==self.serial else{return}
            guard config.capturesAudio else{throw error}
            self.slot.bind(nil)
            self.stream=nil
            try? await s.stopCapture()
            config.capturesAudio=false
            SoundTrace.note(17,-1)
          }
        }
      } catch { if token == self.serial { self.failure?("Couldn’t capture the screen") } }
    }
  }
  func stop() {
    prepared?.task.cancel()
    prepared=nil
    serial += 1
    slot.bind(nil)
    damage.removeAll()
    displayTime=0
    let s = stream
    stream = nil
    s?.stopCapture(completionHandler: { _ in })
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async { [weak self] in
      if self?.stream === stream { self?.failure?("Screen capture stopped") }
    }
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of type: SCStreamOutputType
  ) {
    guard type == .screen, let b = sampleBuffer.imageBuffer,
      let info =
        (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]])?.first,
      let value = info[.status] as? Int, SCFrameStatus(rawValue: value) == .complete
    else { return }
    let timestamp = (info[.displayTime] as? NSNumber).map {
      Double($0.uint64Value) * Self.secondsPerTick
    } ?? sampleBuffer.presentationTimeStamp.seconds
    // The pixel values are already sRGB. ScreenCaptureKit can still attach
    // the 709 transfer function to a buffer explicitly requested as sRGB.
    // Match the source metadata to the stream to prevent a second conversion.
    CVBufferSetAttachment(b,kCVImageBufferTransferFunctionKey,kCVImageBufferTransferFunction_sRGB,.shouldPropagate)
    let dirty=ScreenDamage.regions(info[.dirtyRects],width:CVPixelBufferGetWidth(b),
                                   height:CVPixelBufferGetHeight(b))
    guard slot.offer((b, timestamp, dirty), from: stream) else { return }
    let main = CFRunLoopGetMain()
    CFRunLoopPerformBlock(main, CFRunLoopMode.commonModes.rawValue) { [weak self] in
      guard let self, let (pixel, stamp, regions) = self.slot.take() else { return }
      self.displayTime = stamp
      self.damage=regions
      self.frame?(pixel, self.epoch)
    }
    CFRunLoopWakeUp(main)
  }
}

// Serialize display transactions off the event tap. All state outside queue is main-thread only.
final class DisplayWorker {
  private let queue = DispatchQueue(label: "blackremote.displays", qos: .userInitiated)
  private let lease: DisplayHolding
  private var jobs = 0
  var pending: Bool { jobs > 0 }
  init(_ lease: DisplayHolding = DisplayLease()) { self.lease = lease }
  func observeExit(_ callback: @escaping () -> Void) {
    queue.async { (self.lease as? ScopedDisplays)?.onExit = callback }
  }
  func approveCurrentDisplays() {
    let screens = Layout.read()
    queue.async { (self.lease as? ScopedDisplays)?.approve(screens) }
  }
  // Confirm that a hot-plug, Screen Sharing virtual display, or a dead
  // helper has not taken the place of the session's original main screen.
  func inspect(done: @escaping (Bool) -> Void) {
    queue.async {
      let ok = (self.lease as? ScopedDisplays)?.matches(Layout.read()) ?? self.lease.held
      DispatchQueue.main.async { done(ok) }
    }
  }
  func activate(_ d: Desktop, done: @escaping (Bool) -> Void) {
    jobs += 1
    queue.async {
      let ok: Bool
      do {
        try self.lease.acquire(d)
        ok = true
      } catch { ok = false }
      DispatchQueue.main.async {
        self.jobs -= 1
        done(ok)
      }
    }
  }
  // Behind any in-flight acquisition. A Space switch must not touch a single display mode.
  func retained(done: @escaping (Bool) -> Void) { inspect(done: done) }
  func restore(done: @escaping (Bool) -> Void) {
    jobs += 1
    queue.async {
      let ok = self.lease.release()
      DispatchQueue.main.async {
        self.jobs -= 1
        done(ok)
      }
    }
  }
  func finish() { queue.sync { _ = lease.release() } }
}
#endif
