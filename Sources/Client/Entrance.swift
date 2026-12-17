import AppKit
import QuartzCore

/// Lifetime is bounded by the parent pipe. No permissions or desktop content are
/// shared with the panel process.
final class Entrance {
  private let reveal=OpeningReveal()
  private var helper: Process?, commands: FileHandle?, replies: FileHandle?
  private var response = Data()
  private var ticket: UInt64 = 0
  private(set) var moment: PassageMoment?
  private(set) var ready = false
  var finished: (() -> Void)?
  var eventTiming: ((String) -> Void)?
  // The first frame waits on the wave, but the soft tail never holds input.
  private var serial: UInt64 = 0
  private var stage: PassageStage = .seeking
  private var crossed = false
  private(set) var bridging = false
  private var lostHelper = false
  var active: Bool { moment != nil && !crossed }
  var hasImage: Bool { moment != nil && stage == .image }

  #if MENU_TEST
    var firstAt = 0.0, coveredAt = 0.0
    var testHelperPID: pid_t { helper?.processIdentifier ?? -1 }
  #endif
  func warm() {
    guard helper == nil else { return }
    let proc = Process()
    let input = Pipe()
    let output = Pipe()
    #if MENU_TEST || PAIR_VIEW_TEST
      let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("build")
    #else
      let root = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
    #endif
    proc.executableURL = root.appendingPathComponent(
      "Black Remote Light.app/Contents/MacOS/BlackRemoteLight")
    proc.arguments = ["--light-pipe"]
    proc.standardInput = input
    proc.standardOutput = output
    proc.standardError = FileHandle.nullDevice
    commands = input.fileHandleForWriting
    replies = output.fileHandleForReading
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    replies?.readabilityHandler = { [weak self, weak proc] f in
      let data = f.availableData
      if data.isEmpty { f.readabilityHandler = nil }
      DispatchQueue.main.async {
        guard let self, let proc, self.helper === proc else { return }
        if data.isEmpty {
          self.ready = false
          self.helper = nil
          self.response.removeAll()
          self.commands = nil
          self.replies = nil
          self.unavailable()
          return
        }
        self.response.append(data)
        while let i = self.response.firstIndex(of: 10) {
          let line = String(decoding: self.response[..<i], as: UTF8.self)
          self.response.removeSubrange(...i)
          self.event(line)
        }
      }
    }
    do {
      helper = proc
      try proc.run()
    } catch {
      replies?.readabilityHandler = nil
      helper = nil
      ready = false
    }
  }
  func prime(_ screen: NSScreen) {
    warm()
    send("prime 0 \(Waves.number(screen))")
  }
  func unprime() { if moment == nil { send("idle 0") } }
  private func send(_ line: String) {
    try? commands?.write(contentsOf: Data((line + "\n").utf8))
  }
  private func event(_ line: String) {
    let a = line.split(separator: " ")
    guard a.count == 3 else { return }
    if a[0] == "ready" {
      ready = true
      return
    }
    guard UInt64(a[1]) == ticket, moment != nil else { return }
    switch a[0] {
    case "first":
      eventTiming?("firstLight")
      #if MENU_TEST
        firstAt = Double(a[2]) ?? 0
      #endif
    case "edge":
      guard UInt64(a[2]) == serial else { return }
      reachEdge()
    case "failed", "done": unavailable()
    default: break
    }
  }
  private func unavailable() {
    lostHelper = true
    if hasImage { reachEdge() }
  }
  func start(on screen: NSScreen, point: NSPoint) {
    if moment != nil { cancel() }
    warm()
    ticket &+= 1
    serial = 0
    stage = .seeking
    lostHelper = helper == nil
    crossed = false
    #if MENU_TEST
      firstAt = 0
      coveredAt = 0
    #endif
    let t = CACurrentMediaTime()
    let entry = PassageMoment(start: t, origin: PassageMoment.origin(point, in: screen.frame),
      reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    moment = entry
    let xy = entry.origin
    send("enter \(ticket) \(Waves.number(screen)) \(xy.x) \(xy.y) \(t) \(entry.reduced ? 1 : 0)")
    OpeningReveal.warm()
  }
  func revealImage(_ image:CGImage,on screen:NSScreen) {
    guard active,hasImage,let moment,!lostHelper else {return}
    let id=ticket,revision=serial
    reveal.show(image,on:screen,moment:moment) { [weak self] in
      guard let self,self.ticket==id,self.serial==revision,self.active,self.hasImage else {return}
      self.eventTiming?("imageVisible")
      self.send("visible \(id) \(revision)")
    }
    eventTiming?("imageReveal")
  }
  var canBridge:Bool {crossed && hasImage && reveal.live}
  func updateImage(_ pixel:CVPixelBuffer,id:UInt64) {
    if hasImage {reveal.show(pixel,id:id)}
  }
  func endBridge() {
    bridging=false
    if crossed {reveal.hide()}
  }
  func primaryReady(_ id:UInt64)->Bool {
    !bridging || reveal.readyToLeave(at:id)
  }
  func handoff() {
    // Only bridge the first real presentation on the original desktop.
    // No second copy should cross the native Space boundary.
    if canBridge {
      bridging=true
      eventTiming?("bridgeLive")
    } else {bridging=false;reveal.hide()}
    if crossed && hasImage {send("stop \(ticket)")}
    eventTiming?("imageHandoff")
  }
  func note(_ next: PassageStage) {
    guard moment != nil, next != stage else { return }
    if next != .image {bridging=false;reveal.hide()}
    moment?.note(next,at:CACurrentMediaTime())
    // The serial binds an actual edge presentation to the current image.
    // A network reset or a takeover revokes even an already enqueued reply.
    serial &+= 1
    stage = next
    crossed = false
    let id = ticket, revision = serial
    send("stage \(id) \(revision) \(next.rawValue)")
    guard next == .image else { return }
    if lostHelper { reachEdge(); return }
    // Recover a failed display link only after a real GPU image exists.
    // This deadline can neither complete a network attempt nor synthesize progress.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.55) { [weak self] in
      guard let self, self.ticket == id, self.serial == revision, self.active, self.hasImage
      else { return }
      self.send("stop \(id)")
      self.unavailable()
    }
  }
  private func reachEdge() {
    guard active, hasImage else { return }
    crossed = true
    #if MENU_TEST
      coveredAt = CACurrentMediaTime()
    #endif
    eventTiming?("edge")
    finished?()
  }
  @discardableResult func displayed(_ id:UInt64 = .max)->Bool {
    guard crossed, hasImage else { return true }
    guard reveal.readyToLeave(at:id) else {return false}
    bridging=false
    reveal.hide()
    send("displayed \(ticket) \(serial)")
    moment = nil
    crossed = false
    eventTiming?("lightRelease")
    return true
  }
  func cancel() {
    bridging=false
    reveal.hide()
    send("stop \(ticket)")
    ticket &+= 1
    crossed = false
    moment = nil
  }
  func stop() {
    cancel()
    replies?.readabilityHandler = nil
    try? commands?.close()
    commands = nil
    helper = nil
  }
}
