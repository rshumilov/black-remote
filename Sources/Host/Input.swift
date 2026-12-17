import AppKit
import ApplicationServices
import Security
import OSLog

// The tap never retains CGEvent. A PID is used only to classify the source
// in memory. A signature lookup for diagnostics happens off the tap.
struct LocalOrigin {
  private static let log = Logger(subsystem: "BlackRemote", category: "LocalPriority")
  enum Group: Int { case motion = 1, modifier, key, wheel, pointer }
  enum Owner: Int { case system, other, launcher, agent, host, jump }
  let group: Group
  let owner: Owner
  let pid: pid_t
  let state: Int64
  let marked: Bool
  let voice: Bool
  let remoteTask: Bool

  var isMirror: Bool {
    guard owner == .launcher || owner == .agent, marked,
          state > Int64(CGEventSourceStateID.hidSystemState.rawValue) else { return false }
    // A verified task can drive a pointer, buttons, scrolling or typing
    // after dictation has ended. Hardware input can never reach this branch.
    return group == .modifier || remoteTask || (voice && (owner == .launcher || group == .key))
  }

  func trace() {
    let mode = state == 0 ? 0 : state == 1 ? 1 : state > 1 ? 2 : 3
    let flags = group.rawValue | (mode << 4) | (marked ? 64 : 0) | (voice ? 128 : 0)
    DispatchQueue.global(qos: .utility).async {
      var category = owner
      if owner == .other && pid > 1 {
        var code: SecCode?, policy: SecRequirement?
        let guest = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        let rule = "anchor apple generic and identifier \"com.p5sys.jump.connect\" and certificate leaf[subject.OU] = \"2HCKV38EEC\""
        if SecCodeCopyGuestWithAttributes(nil, guest, [], &code) == errSecSuccess, let code,
           SecRequirementCreateWithString(rule as CFString, [], &policy) == errSecSuccess,
           SecCodeCheckValidity(code, [], policy) == errSecSuccess { category = .jump }
      }
      // Exactly one coarse record on a live-to-local transition. No telemetry
      // or diagnostic file is required in the ordinary app.
      Self.log.notice("Local pause flags=\(flags, privacy: .public) source=\(category.rawValue, privacy: .public)")
      SoundTrace.note(47, flags, category.rawValue)
    }
  }
}

// Local observation is listen-only. The callback never looks up local characters or keycodes.
final class LocalPriority {
  let launcher = LauncherInput()
  private var tap: CFMachPort?, source: CFRunLoopSource?
  let marker = Int64.random(in: 1...Int64.max)
  var activity: ((LocalOrigin) -> Void)?, interrupted: (() -> Void)?
  var readingVoice: (() -> Bool)?
  var hasControl: (() -> Bool)?
  var remoteEvent: ((CGEventType,CGEvent)->Void)?
  private(set) var healthy = false
  func install() -> Bool {
    let types: [CGEventType] = [
      .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel, .leftMouseDown, .leftMouseUp,
      .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .leftMouseDragged,
      .rightMouseDragged, .otherMouseDragged,
    ]
    let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
        eventsOfInterest: mask,
        callback: { _, kind, event, ref in
          let me = Unmanaged<LocalPriority>.fromOpaque(ref!).takeUnretainedValue()
          if kind == .tapDisabledByTimeout || kind == .tapDisabledByUserInput {
            me.healthy = false
            DispatchQueue.main.async { [weak me] in me?.interrupted?() }
          } else if event.getIntegerValueField(.eventSourceUserData) != me.marker {
            if kind != .mouseMoved || event.getIntegerValueField(.mouseEventDeltaX) != 0
              || event.getIntegerValueField(.mouseEventDeltaY) != 0
            {
              let group: LocalOrigin.Group
              switch kind {
              case .mouseMoved: group = .motion
              case .flagsChanged: group = .modifier
              case .keyDown, .keyUp: group = .key
              case .scrollWheel: group = .wheel
              default: group = .pointer
              }
              let pid = pid_t(exactly: event.getIntegerValueField(.eventSourceUnixProcessID)) ?? -1
              let owner: LocalOrigin.Owner
              if pid == 0 { owner = .system }
              else if pid == getpid() { owner = .host }
              else if let primary = me.launcher.isPrimary(pid) { owner = primary ? .launcher : .agent }
              else { owner = .other }
              let origin = LocalOrigin(group: group, owner: owner, pid: pid,
                state: event.getIntegerValueField(.eventSourceStateID),
                marked: event.getIntegerValueField(.eventSourceUserData) != 0,
                voice: me.readingVoice?() == true,
                remoteTask: me.launcher.startedHere(pid) && me.hasControl?() == true)
              if !origin.isMirror { me.activity?(origin) }
            }
          } else if kind == .leftMouseDragged || kind == .leftMouseDown || kind == .leftMouseUp ||
                      kind == .mouseMoved || kind == .scrollWheel {
            me.remoteEvent?(kind,event)
          }
          return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return false }
    tap = port
    source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    healthy = CGEvent.tapIsEnabled(tap: port)
    return healthy
  }
  func stop() {
    healthy = false
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let tap { CFMachPortInvalidate(tap) }
    source = nil
    tap = nil
  }
  deinit { stop() }
}

final class RemoteInput {
  var beforePost: ((CGEventType,CGEvent)->Void)?
  private var held = Held(), last = CGPoint.zero
  private var trackpad = TrackpadReplay()
  var primaryOnly: Bool {
    held.buttons == [0] && held.keys.isEmpty &&
      CGEventSource.buttonState(.combinedSessionState,button:.left)
  }
  private var screen: CGRect?
  private var previousPosition: CGPoint?
  func updateBounds() {
    screen = CGDisplayBounds(CGMainDisplayID())
    previousPosition = nil
    trackpad.reset()
  }
  func dropBounds() {
    screen = nil
    previousPosition = nil
    trackpad.reset()
  }
  private let source = CGEventSource(stateID: .privateState)
  private let marker: Int64
  init(_ marker: Int64) {
    self.marker = marker
    source?.localEventsSuppressionInterval = 0
  }
  func sendEditorCommand(_ stroke: Stroke, to pid: pid_t) {
    let flags = CGEventFlags(rawValue: stroke.flags).intersection([
      .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, .maskAlphaShift
    ])
    guard pid > 1, stroke.valid, stroke.action == .keyDown, stroke.repeated != true,
          LauncherInput.editorCommand(stroke.key, flags: flags),
          let down = CGEvent(keyboardEventSource: source, virtualKey: stroke.key, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: stroke.key, keyDown: false)
    else { return }
    for event in [down, up] {
      event.flags = flags
      event.setIntegerValueField(.eventSourceUserData, value: marker)
      event.postToPid(pid)
    }
  }
  private func post(_ event: CGEvent?, _ s: Stroke) {
    guard let event else { return }
    let allowed: CGEventFlags = [
      .maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn, .maskAlphaShift,
    ]
    event.flags = CGEventFlags(rawValue: s.flags).intersection(allowed)
    // Adjacent network samples are already merged before posting. A second
    // merge here can drop intermediate deltas while a window is tracking.
    if s.action == .drag { event.flags.insert(.maskNonCoalesced) }
    event.setIntegerValueField(.eventSourceUserData, value: marker)
    if s.action == .move || event.type == .scrollWheel ||
          (s.button==0 && (s.action == .down || s.action == .drag || s.action == .up)) {
      beforePost?(event.type,event)
    }
    event.post(tap: .cgSessionEventTap)
  }
  func accept(_ s: Stroke) {
    guard s.valid else { return }
    if s.action == .release {
      for up in held.release() { emit(up, point: last) }
      previousPosition = nil
      trackpad.reset()
      return
    }
    if s.action == .down { trackpad.reset() }
    if s.repeated == true && !held.keys.contains(s.key) { return }
    if s.action == .up && !held.buttons.contains(s.button) { return }
    if s.action == .keyUp && !held.keys.contains(s.key) { return }
    if s.action == .drag && !held.buttons.contains(s.button) { return }
    held.update(s)
    if [.move, .drag, .down, .up, .scroll].contains(s.action) {
      let b = screen ?? CGDisplayBounds(CGMainDisplayID())
      last = CGPoint(x: b.minX + s.x * max(0, b.width - 1), y: b.minY + s.y * max(0, b.height - 1))
    }
    emit(s, point: last)
  }
  private func emit(_ s: Stroke, point: CGPoint) {
    switch s.action {
    case .keyDown, .keyUp, .flags:
      let down = s.action == .flags
        ? (s.modifierDown ?? ((s.flags & modifierMask(s.key)) != 0)) : s.action == .keyDown
      guard let e = CGEvent(keyboardEventSource: source, virtualKey: s.key, keyDown: down) else {
        return
      }
      if s.action == .flags { e.type = .flagsChanged }
      // AppKit turns a repeated printable key into a press-and-hold gesture.
      // White has already resolved that choice and supplied each character.
      if s.repeated == true && s.text == nil {
        e.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
      }
      if let text = s.text, !text.isEmpty {
        Array(text.utf16).withUnsafeBufferPointer {
          e.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress!)
        }
      }
      post(e, s)
    case .scroll:
      guard let delivery = trackpad.make(s, at: point, source: source, time: now()) else { return }
      // The responder for a pinch is picked at the cursor, independently
      // of the CGEvent's location. The previous hover can be coalesced.
      if delivery.anchor, held.buttons.isEmpty, let cursor = CGEvent(source:nil)?.location,
         hypot(cursor.x-point.x, cursor.y-point.y) > 0.75 {
        let hover = CGEvent(mouseEventSource:source,mouseType:.mouseMoved,
                            mouseCursorPosition:point,mouseButton:.left)
        post(hover, Stroke(action:.move, x:s.x, y:s.y, flags:s.flags))
        previousPosition = point
      }
      post(delivery.event, s)
    case .move, .drag, .down, .up:
      let types: [CGEventType]
      switch s.action {
      case .down: types = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
      case .up: types = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
      case .drag: types = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
      default: types = [.mouseMoved, .mouseMoved, .mouseMoved]
      }
      let e = CGEvent(
        mouseEventSource: source, mouseType: types[s.button], mouseCursorPosition: point,
        mouseButton: [.left, .right, .center][s.button])
      if (s.action == .drag || s.action == .move), let previousPosition {
        // Absolute position stays authoritative. Supply the corresponding
        // local delta for views that handle motion via deltaX and deltaY.
        let delta = PixelMotion.delta(from: previousPosition, to: point)
        e?.setIntegerValueField(.mouseEventDeltaX, value: delta.x)
        e?.setIntegerValueField(.mouseEventDeltaY, value: delta.y)
      }
      previousPosition = point
      e?.setIntegerValueField(.mouseEventClickState, value: Int64(s.clicks))
      post(e, s)
    case .release: break
    }
  }
}

struct TrackpadReplay {
  struct Delivery {
    let event: CGEvent
    let anchor: Bool
  }
  private enum Stage { case pan, lifted, coast, zoom }
  private var stage: Stage?
  private var fraction = CGPoint.zero
  private var last = -Double.infinity
  mutating func reset() { self = TrackpadReplay() }

  // AppKit and Quartz assign different values even for ordinary changes.
  private static func phase(_ value: UInt8) -> Int64 {
    switch value {
    case 1: return 1
    case 2, 4: return 2
    case 8: return 4
    case 16: return 8
    case 32: return 128
    default: return 0
    }
  }
  private static func inertia(_ value: UInt8) -> Int64 {
    switch value {
    case 1: return 1
    case 2, 4: return 2
    case 8, 16: return 3
    default: return 0
    }
  }

  // CoreGraphics has no named magnify constructor. Validate the actual
  // AppKit event on this OS before posting. Never synthesize a modifier key.
  private static func magnify(_ amount: Double, phase: Int64, point: CGPoint,
                              source: CGEventSource?) -> CGEvent? {
    guard let type = CGEventType(rawValue: 29), let subtype = CGEventField(rawValue: 110),
          let progress = CGEventField(rawValue: 132), let delta = CGEventField(rawValue: 113),
          let event = CGEvent(source: source) else { return nil }
    event.type = type
    event.location = point
    event.setIntegerValueField(subtype, value: 8)
    event.setIntegerValueField(progress, value: phase)
    event.setDoubleValueField(delta, value: amount)
    guard let native = NSEvent(cgEvent: event), native.type == .magnify,
          Self.phase(UInt8(truncatingIfNeeded:native.phase.rawValue)) == phase,
          abs(native.magnification - amount) < 0.000001 else { return nil }
    return event
  }

  mutating func make(_ s: Stroke, at point: CGPoint, source: CGEventSource?, time: Double) -> Delivery? {
    guard s.action == .scroll, s.valid, time.isFinite, point.x.isFinite, point.y.isFinite else { return nil }
    guard let phase = s.trackPhase, let momentum = s.trackMomentum else {
      reset()
      guard let e = CGEvent(scrollWheelEvent2Source:source, units:.pixel, wheelCount:2,
                            wheel1:Int32(s.dy.rounded()), wheel2:Int32(s.dx.rounded()), wheel3:0)
      else { return nil }
      e.location = point
      return Delivery(event:e, anchor:false)
    }
    let step = momentum == 0 ? phase : momentum
    let kind: Stage = s.pinch != nil ? .zoom : (momentum == 0 ? .pan : .coast)
    let fresh = time - last > 0.3
    let anchor = momentum == 0 && (step == 1 || (step == 0 && (fresh || stage != kind)))
    if step == 32 || anchor { reset() }
    if step == 1, kind == .coast, (stage != .lifted && stage != .pan || fresh) { return nil }
    if step != 0, step != 1, step != 32, stage != kind { return nil }
    if step == 16 || (step == 8 && kind != .pan) { stage = nil }
    else { stage = step == 8 ? .lifted : kind }
    last = time
    if let amount = s.pinch {
      fraction = .zero
      guard let e = Self.magnify(amount, phase: Self.phase(phase), point: point, source: source)
      else { reset(); return nil }
      return Delivery(event:e, anchor:anchor)
    }
    // scrollingDeltaX/Y use integral point fields. Carry subpixel movement
    // on each axis separately, including the handoff to momentum scrolling.
    let x = s.dx + fraction.x, y = s.dy + fraction.y
    let ix = x.rounded(.toNearestOrEven), iy = y.rounded(.toNearestOrEven)
    fraction = CGPoint(x: x-ix, y: y-iy)
    if ix == 0 && iy == 0 && (step == 0 || step == 2 || step == 4) { return nil }
    guard let event = CGEvent(scrollWheelEvent2Source:source, units:.pixel, wheelCount:2,
                              wheel1:Int32(iy), wheel2:Int32(ix), wheel3:0) else { return nil }
    event.location = point
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value:1)
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value:Self.phase(phase))
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value:Self.inertia(momentum))
    return Delivery(event:event, anchor:anchor)
  }
}

final class SessionSafety {
  private let queries=DispatchQueue(label:"BlackRemote.console",qos:.userInteractive)
  private(set) var inactive = false
  private var revision:UInt64=0
  var usable: Bool {
    !inactive && Self.consoleReady()
  }
  private static func consoleReady()->Bool {
    guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else {
      return false
    }
    return d[kCGSessionOnConsoleKey as String] as? Bool == true
      && d[kCGSessionLoginDoneKey as String] as? Bool == true
      && d["CGSSessionScreenIsLocked"] as? Bool != true
  }
  // WindowServer may block this call behind a whole compositor pass.
  // Never keep an approval between batches or across a console change.
  func review(_ finish:@escaping (Bool,Double)->Void) {
    guard !inactive else {finish(false,now());return}
    let stamp=revision
    queries.async { [weak self] in
      let ready=Self.consoleReady()
      let checked=now()
      // Wake the event loop directly, including during menu tracking.
      // A delayed video callback must not hold a completed console check.
      let main=CFRunLoopGetMain()
      CFRunLoopPerformBlock(main,CFRunLoopMode.commonModes.rawValue) {
        guard let self else {finish(false,checked);return}
        finish(ready && !self.inactive && stamp==self.revision,checked)
      }
      CFRunLoopWakeUp(main)
    }
  }
  func observe(_ change: @escaping (Bool) -> Void) {
    let ws = NSWorkspace.shared.notificationCenter
    for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.willSleepNotification]
    {
      _ = ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.revision &+= 1
        self?.inactive = true
        change(true)
      }
    }
    for name in [NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didWakeNotification] {
      _ = ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        self?.revision &+= 1
        self?.inactive = false
        change(self?.usable != true)
      }
    }
    let d = DistributedNotificationCenter.default()
    for (name, locked) in [
      ("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false),
    ] {
      _ = d.addObserver(forName: Notification.Name(name), object: nil, queue: .main) {
        [weak self] _ in
        self?.revision &+= 1
        self?.inactive = locked
        change(locked || self?.usable != true)
      }
    }
  }
}
