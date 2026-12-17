import AppKit

enum ClientPeer {
  #if BR_DUPLEX
    static let name = Route.peerName
  #else
    static let name = "Black"
  #endif
}

/// A large first target inside the native menu. Normal press-drag-release,
/// click-click, VoiceOver and keyboard selection share one guarded action.
final class ConnectionCommand: NSView {
  private var inside = false
  private var wasDown = false
  private var tracking: Timer?
  private var region: NSTrackingArea?
  private var pressed = false
  private var hover = false { didSet { if oldValue != hover { needsDisplay = true } } }
  private var label = "Connect to \(ClientPeer.name)"
  private(set) var activationPoint = NSPoint.zero
  var compact = false
  var perform: (() -> Void)?
  var selected = false { didSet { needsDisplay = true } }
  override init(frame: NSRect) {
    super.init(frame: frame)
    setAccessibilityElement(true)
    setAccessibilityRole(.menuItem)
    setAccessibilityLabel(label)
  }
  required init?(coder: NSCoder) { fatalError() }
  func update(_ title: String, active: Bool, cancel: Bool = false) {
    label = title
    setAccessibilityLabel(title)
    needsDisplay = true
  }
  override func accessibilityPerformPress() -> Bool {
    activate(at: menuCenter)
    return true
  }
  func begin() {
    end()
    pressed = false
    wasDown = NSEvent.pressedMouseButtons & 1 != 0
    let timer = Timer(timeInterval: 1.0 / 144.0, repeats: true) { [weak self] _ in
      self?.observePointer()
    }
    tracking = timer
    RunLoop.main.add(timer, forMode: .eventTracking)
    RunLoop.main.add(timer, forMode: .common)
  }
  func end() {
    tracking?.invalidate()
    tracking = nil
    selected = false
    hover = false
    inside = false
  }
  override func updateTrackingAreas() {
    if let region { removeTrackingArea(region) }
    let area = NSTrackingArea(
      rect: bounds,
      options: [.mouseEnteredAndExited, .activeAlways, .enabledDuringMouseDrag, .inVisibleRect],
      owner: self)
    addTrackingArea(area)
    region = area
    super.updateTrackingAreas()
  }
  private var menuCenter: NSPoint {
    guard let window else { return NSEvent.mouseLocation }
    return window.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil))
  }
  private func hit(_ point: NSPoint = NSEvent.mouseLocation) -> Bool {
    guard let window, window.isVisible else { return false }
    return bounds.contains(
      convert(window.convertPoint(fromScreen: point), from: nil))
  }
  private func observePointer() {
    let down = NSEvent.pressedMouseButtons & 1 != 0
    let point = NSEvent.mouseLocation
    let hitNow = hit(point)
    inside = hitNow
    hover = hitNow
    if wasDown && !down && hitNow { activate(at: point) }
    wasDown = down
  }
  func activate(at point: NSPoint? = nil) {
    guard !pressed, enclosingMenuItem?.isEnabled != false, enclosingMenuItem?.isHidden != true
      else { return }
    pressed = true
    activationPoint = point ?? (hit() ? NSEvent.mouseLocation : menuCenter)
    end()
    perform?()
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseEntered(with event: NSEvent) { inside = true; hover = true }
  override func mouseExited(with event: NSEvent) { inside = false; hover = false }
  override func mouseDown(with event: NSEvent) {
    wasDown = true
    inside = true
    hover = true
  }
  override func mouseDragged(with event: NSEvent) { inside = hit(); hover = inside }
  override func mouseUp(with event: NSEvent) {
    let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    if hit(point) { activate(at: point) }
  }
  override func draw(_ dirtyRect: NSRect) {
    let hot = hover || selected
    if hot {
      NSColor.selectedContentBackgroundColor.setFill()
      NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 10, yRadius: 10).fill()
    }
    let fg = hot ? NSColor.selectedMenuItemTextColor : .labelColor
    if compact {
      let attrs: [NSAttributedString.Key:Any] = [
        .font:NSFont.menuFont(ofSize:0), .foregroundColor:fg
      ]
      let text = label as NSString
      let h = text.size(withAttributes:attrs).height
      text.draw(at:NSPoint(x:20,y:round(bounds.midY-h*0.5)),withAttributes:attrs)
      return
    }
    let style = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
      .applying(.init(paletteColors: [fg]))
    if let icon = NSImage(
      systemSymbolName: StatusGlyph.whiteSymbol,
      accessibilityDescription: nil)?.withSymbolConfiguration(style)
    {
      icon.draw(
        at: NSPoint(x: 28 - icon.size.width * 0.5, y: round(bounds.midY - icon.size.height * 0.5)),
        from: .zero, operation: .sourceOver, fraction: 1)
    }
    let attrs: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: fg,
    ]
    let text = label as NSString
    let h = text.size(withAttributes: attrs).height
    text.draw(at: NSPoint(x: 49, y: round(bounds.midY - h * 0.5)), withAttributes: attrs)
  }
}
