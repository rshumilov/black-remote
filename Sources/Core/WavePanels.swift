import AppKit
import Metal
import QuartzCore

private final class LightPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
  let metal = CAMetalLayer()
  private let commands: MTLCommandQueue
  private var pending = 0
  #if MENU_TEST
    private(set) var presented = 0
  #endif

  init?(on screen: NSScreen, gpu: WaveGPU) {
    guard let queue = gpu.device.makeCommandQueue() else { return nil }
    commands = queue
    super.init(
      contentRect: screen.frame,
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
      defer: false)
    hasShadow = false
    isOpaque = false
    backgroundColor = .clear
    isReleasedWhenClosed = false
    animationBehavior = .none
    ignoresMouseEvents = true
    hidesOnDeactivate = false
    isExcludedFromWindowsMenu = true
    isRestorable = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
    level = .statusBar
    metal.device = gpu.device
    metal.isOpaque = false
    metal.pixelFormat = .bgra8Unorm
    metal.displaySyncEnabled = true
    metal.maximumDrawableCount = 3
    metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    contentView?.wantsLayer = true
    contentView?.layer = metal
    contentView?.setAccessibilityElement(false)
    fit(screen)
  }
  func fit(_ display: NSScreen) {
    if frame != display.frame { setFrame(display.frame, display: false) }
    let s = min(display.backingScaleFactor, 3200.0 / max(1, frame.width))
    metal.contentsScale = s
    metal.drawableSize = CGSize(
      width: (s * frame.width).rounded(), height: (s * frame.height).rounded())
  }
  func paint(_ moment: WaveMoment, at time: Double, gpu: WaveGPU) {
    guard pending < 2, let command = commands.makeCommandBuffer(),
      let drawable = metal.nextDrawable(),
      gpu.encode(
        command, target: drawable.texture, source: nil, moment: moment, time: time, mode: .light)
    else { return }
    pending += 1
    command.addCompletedHandler { [weak self] _ in DispatchQueue.main.async { self?.pending -= 1 } }
    #if MENU_TEST
      drawable.addPresentedHandler { [weak self] d in
        if d.presentedTime > 0 { DispatchQueue.main.async { self?.presented += 1 } }
      }
    #endif
    command.present(drawable)
    command.commit()
  }
}

// All windows are transparent, nonactivating, click-through and short-lived.
// Never obtain a local screenshot. The client's only texture source is its decoder.
final class Waves: NSObject {
  private var panels: [CGDirectDisplayID: LightPanel] = [:]
  // While recording, a newly created light panel would be outside the
  // filter's original window list. Existing panels can still resize.
  private var fixedPanels = false
  func pinForCapture() -> Set<CGWindowID> {
    fixedPanels = true
    return Set(panels.values.compactMap { panel -> CGWindowID? in
      guard panel.windowNumber > 0 else { return nil }
      return CGWindowID(panel.windowNumber)
    })
  }
  private var clock: CADisplayLink?
  private var expiry: DispatchWorkItem?
  private var single: CGDirectDisplayID?
  private(set) var moment: WaveMoment?
  #if MENU_TEST
    private(set) var plays = 0
    var visiblePanels: Int {
      panels.values.filter {
        $0.isVisible && $0.isOnActiveSpace && !$0.canBecomeKey && !$0.canBecomeMain
          && $0.ignoresMouseEvents && $0.frame == $0.screen?.frame && $0.presented > 0
      }.count
    }
  #endif
  private var lastLens = false
  var refract: ((WaveMoment?) -> Void)?
  static func number(_ screen: NSScreen) -> CGDirectDisplayID {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
      ?? 0
  }
  static func anchor(on screen: NSScreen) -> CGFloat {
    let point = NSEvent.mouseLocation
    if screen.frame.contains(point) {
      return max(0.02, min(0.98, (point.x - screen.frame.minX) / screen.frame.width))
    }
    return 0.78
  }
  override init() {
    super.init()
    WaveGPU.warm()
    NotificationCenter.default.addObserver(
      self, selector: #selector(fit),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(cancel),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }
  func play(on screen: NSScreen?, anchor: CGFloat, returning: Bool = false, waiting: Bool = false) {
    cancel()
    guard let display = screen ?? NSScreen.screens.first else { return }
    #if MENU_TEST
      plays += 1
    #endif
    single = screen.map(Self.number)
    let now = CACurrentMediaTime()
    moment = WaveMoment(
      start: now, anchor: anchor, returning: returning,
      reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, ready: waiting ? nil : now
    )
    fit()
    let link = display.displayLink(target: self, selector: #selector(tick(_:)))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    link.add(to: .main, forMode: .common)
    clock = link
    let task = DispatchWorkItem { [weak self] in self?.cancel() }
    expiry = task
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.8, execute: task)
  }
  func ready() {
    if moment?.ready == nil { moment?.ready = CACurrentMediaTime() }
  }
  @objc private func fit() {
    guard moment != nil, let gpu = WaveGPU.shared else { return }
    let targets = NSScreen.screens.filter { single == nil || single == Self.number($0) }
    for id in Array(panels.keys) where !targets.contains(where: { Self.number($0) == id }) {
      panels.removeValue(forKey: id)?.close()
    }
    for target in targets {
      let id = Self.number(target)
      if let panel = panels[id] {
        panel.fit(target)
      } else if !fixedPanels, let panel = LightPanel(on: target, gpu: gpu) {
        panels[id] = panel
        panel.orderFrontRegardless()
      }
    }
  }
  @objc private func tick(_ link: CADisplayLink) {
    guard link === clock, let current = moment else { return }
    let time = CACurrentMediaTime()
    guard time < current.finish else {
      cancel()
      return
    }
    guard let gpu = WaveGPU.shared else { return }
    if panels.isEmpty { fit() }
    for panel in panels.values { panel.paint(current, at: time, gpu: gpu) }
    if !current.reduced && time - current.start < current.travel {
      lastLens = true
      refract?(current)
    } else if lastLens {
      lastLens = false
      refract?(nil)
    }
  }
  @objc func cancel() {
    expiry?.cancel()
    expiry = nil
    clock?.invalidate()
    clock = nil
    moment = nil
    fixedPanels = false
    if lastLens { refract?(nil) }
    lastLens = false
    for panel in panels.values { panel.close() }
    panels.removeAll()
  }
}
