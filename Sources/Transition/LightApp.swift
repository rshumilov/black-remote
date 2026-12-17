import AppKit
import Metal
import QuartzCore

// A single transparent panel follows the release point through the Space
// handoff. It only ever receives milestones and coordinates from the client.
private final class Curtain: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    frameRect
  }
}

private final class LightApp: NSObject, NSApplicationDelegate {
  private var gpu: PassageGPU!
  private var queue: MTLCommandQueue!
  private var clock: CADisplayLink?
  private var panel: Curtain?
  private var metal: CAMetalLayer?
  private var moment: PassageMoment?
  private var token: UInt64 = 0, screenID: UInt32 = 0
  private var pending = 0, first = false, ending = false
  private var prepared = false, edgeSent = false
  private var serial: UInt64 = 0
  private var lastDraw = 0.0
  private func send(_ event: String) {
    print(event, token, CACurrentMediaTime())
    fflush(stdout)
  }
  func applicationDidFinishLaunching(_ note: Notification) {
    _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
    guard let renderer = try? PassageGPU(), let commands = renderer.device.makeCommandQueue() else {
      exit(2)
    }
    gpu = renderer
    queue = commands
    send("ready")
    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
      while let line = readLine() {
        DispatchQueue.main.async { self?.handle(line) }
      }
      DispatchQueue.main.async { NSApp.terminate(nil) }
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(switchSpace),
      name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(clear),
      name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(clear),
      name: NSWorkspace.screensDidSleepNotification, object: nil)
  }
  @objc private func switchSpace() { if moment != nil { paint() } }
  private func prepare(_ id: UInt32) {
    guard
      let screen = NSScreen.screens.first(where: {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
          == id
      })
    else { return }
    if screenID == id && panel?.frame == screen.frame && metal != nil { return }
    clear()
    panel?.close()
    screenID = id
    let w = Curtain(
      contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    w.animationBehavior = .none
    w.collectionBehavior = [
      .canJoinAllApplications, .canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary,
    ]
    w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
    w.hasShadow = false
    w.isOpaque = false
    w.alphaValue = 0
    w.isReleasedWhenClosed = false
    w.isRestorable = false
    w.isExcludedFromWindowsMenu = true
    w.ignoresMouseEvents = true
    w.hidesOnDeactivate = false
    w.backgroundColor = .clear
    let m = CAMetalLayer()
    m.device = gpu.device
    m.displaySyncEnabled = true
    m.maximumDrawableCount = 3
    m.pixelFormat = .bgra8Unorm
    m.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    m.isOpaque = false
    m.backgroundColor = NSColor.clear.cgColor
    w.contentView?.wantsLayer = true
    w.contentView?.layer = m
    w.contentView?.setAccessibilityElement(false)
    w.setFrame(screen.frame, display: false)
    m.contentsScale = screen.backingScaleFactor
    m.drawableSize = CGSize(
      width: screen.frame.width * screen.backingScaleFactor,
      height: screen.frame.height * screen.backingScaleFactor)
    panel = w
    metal = m
  }
  private func primePanel() {
    guard !prepared, let panel, let metal, let drawable = metal.nextDrawable(),
      let buffer = queue.makeCommandBuffer() else { return }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
    guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
    encoder.endEncoding()
    panel.alphaValue = 0
    panel.orderFrontRegardless()
    buffer.present(drawable)
    buffer.commit()
    CATransaction.flush()
    prepared = true
  }
  private func handle(_ line: String) {
    let args = line.split(separator: " ")
    guard args.count >= 2, let id = UInt64(args[1]) else { return }
    if args[0] == "prime", args.count == 3, let screen = UInt32(args[2]), moment == nil {
      prepare(screen)
      primePanel()
      return
    }
    if args[0] == "idle", moment == nil {
      clear()
      return
    }
    if args[0] == "enter", args.count == 7, let screen = UInt32(args[2]),
      let x = Float(args[3]), let y = Float(args[4]), let start = Double(args[5]),
      start.isFinite, (0...1).contains(x), (0...1).contains(y)
    {
      if moment != nil { clear() }
      prepare(screen)
      token = id
      guard let panel, let display = panel.screen, screenID == screen else {
        send("failed")
        return
      }
      let t = CACurrentMediaTime()
      guard t-start < 0.35 else { send("failed"); return }
      moment = PassageMoment(start: max(start,t-0.017), origin: SIMD2(x,y), reduced: args[6] == "1")
      first = false
      ending = false
      edgeSent = false
      serial = 0
      lastDraw = 0
      panel.alphaValue = 1
      if !prepared { panel.orderFrontRegardless() }
      paint()
      CATransaction.flush()
      let link = display.displayLink(target: self, selector: #selector(paint))
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
      clock = link
      link.add(to: .main, forMode: .common)
    } else if id == token && args[0] == "stop" {
      clear()
    } else if id == token, args[0] == "visible", args.count==3,
              UInt64(args[2]) == serial, !edgeSent {
      moment?.visible(at:CACurrentMediaTime())
      paint()
    } else if id == token, args[0] == "stage", args.count == 4,
              let n = UInt64(args[2]), n > serial,
              let stage = PassageStage(rawValue: String(args[3])), moment != nil {
      serial = n
      edgeSent = false
      moment?.note(stage, at: CACurrentMediaTime())
      if stage == .image {
        // An unresponsive parent must not leave a glass edge on another app.
        DispatchQueue.main.asyncAfter(deadline: .now()+3.5) { [weak self] in
          guard let self, self.token == id, self.serial == n, self.moment != nil else { return }
          self.clear()
        }
      }
      paint()
    } else if id == token, args[0] == "displayed", args.count == 3,
              UInt64(args[2]) == serial, edgeSent {
      moment?.release(at: CACurrentMediaTime())
      paint()
    }
  }
  @objc private func paint() {
    guard let m = metal, var current = moment, !ending, pending < 2 else { return }
    let t = CACurrentMediaTime()
    if current.resting && t - lastDraw < (current.reduced ? 0.3 : 0.05) { return }
    guard let draw = m.nextDrawable(), let command = queue.makeCommandBuffer() else { return }
    current.advance(to: max(t, clock?.targetTimestamp ?? t+1.0/60))
    moment = current
    lastDraw = t
    let id = token, n = serial
    let reached = current.atEdge, final = current.finished
    guard gpu.draw(command, into: draw.texture, moment: current) else { return }
    ending = final
    pending += 1
    command.addCompletedHandler { [weak self] _ in DispatchQueue.main.async { self?.pending -= 1 } }
    draw.addPresentedHandler { [weak self] d in
      DispatchQueue.main.async {
        guard let self, self.token == id, self.moment != nil else { return }
        guard d.presentedTime > 0 else {
          if final { self.ending = false }
          return
        }
        if !self.first && !final {
          self.first = true
          self.send("first")
        }
        if reached && self.serial == n && !self.edgeSent {
          self.edgeSent = true
          print("edge", id, n)
          fflush(stdout)
        }
        if final && self.serial == n { self.clear() }
      }
    }
    command.present(draw)
    command.commit()
  }
  @objc private func clear() {
    clock?.invalidate()
    clock = nil
    prepared = false
    panel?.orderOut(nil)
    if moment != nil { send("done") }
    moment = nil
  }
  func applicationWillTerminate(_ n: Notification) { clear() }
}
@main enum LightMain {
  static func main() {
    #if BR_LIGHT_BLACK
    let ownerID = "org.blackremote.community.host"
    #else
    let ownerID = "org.blackremote.community.client"
    #endif
    guard CommandLine.arguments.contains("--light-pipe"), isatty(STDIN_FILENO) == 0,
          getppid()>1,let parent=NSRunningApplication(processIdentifier:getppid()),
          parent.bundleIdentifier==ownerID,
          let helper=parent.bundleURL?.appendingPathComponent("Contents/Helpers/Black Remote Light.app"),
          helper.resolvingSymlinksInPath().path==Bundle.main.bundleURL.resolvingSymlinksInPath().path
    else {return}
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = LightApp()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
