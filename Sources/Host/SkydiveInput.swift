import AppKit
import ApplicationServices
import Security

// Identity verification runs off the tap. The foreground document can
// keep focus even while the verified launcher's text editor is visible.
final class LauncherInput {
  private static let bundle = "com.openai.sky.dive"
  private static let targets = [bundle, bundle + ".agent"]
  private let verifier = DispatchQueue(label: "BlackRemote.launcher.identity", qos: .userInitiated)
  private let workspace = NSWorkspace.shared.notificationCenter
  private var observations: [NSObjectProtocol] = []
  private var verified = [pid_t: NSRunningApplication]()
  private var exits = [pid_t: DispatchSourceProcess]()
  private var launcher: pid_t?
  // A task can continue after the text panel closes or the voice reader
  // stops. Bind it to these running, verified instances and this owner.
  private var taskOwners = Set<pid_t>()
  private var showing = false
  private var field: AXUIElement?
  private var directed = Set<UInt16>()
  private var triggered: Double = 0

  init() {
    for event in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      observations.append(workspace.addObserver(forName: event, object: nil, queue: .main) {
        [weak self] note in
        guard let self, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier, Self.targets.contains(id) else { return }
        if event == NSWorkspace.didLaunchApplicationNotification { self.verify(app, id) }
        else { self.forget(app.processIdentifier) }
      })
    }
    for id in Self.targets {
      for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) { verify(app, id) }
    }
  }
  deinit {
    for item in observations { workspace.removeObserver(item) }
    for source in exits.values { source.cancel() }
  }
  private func forget(_ pid: pid_t) {
    taskOwners.remove(pid)
    exits.removeValue(forKey: pid)?.cancel()
    verified.removeValue(forKey: pid)
    if pid == launcher { taskOwners.removeAll(); launcher = nil; reset() }
  }
  private func verify(_ app: NSRunningApplication, _ id: String) {
    let pid = app.processIdentifier
    guard pid > 1, !app.isTerminated else { return }
    verifier.async { [weak self] in
      let guest = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
      let requirement = "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"2DC432GLL2\""
      var code: SecCode?, policy: SecRequirement?
      guard SecCodeCopyGuestWithAttributes(nil, guest, [], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(requirement as CFString, [], &policy) == errSecSuccess,
            SecCodeCheckValidity(code, [], policy) == errSecSuccess else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, !app.isTerminated, app.bundleIdentifier == id else { return }
        self.forget(pid)
        let watch = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        watch.setEventHandler { [weak self] in self?.forget(pid) }
        self.verified[pid] = app
        self.exits[pid] = watch
        if id == Self.bundle { self.launcher = pid }
        watch.resume()
      }
    }
  }

  // Called on the main run loop. Only live, signature-checked instances
  // registered above can match. A missing entry always keeps local priority.
  func isPrimary(_ pid: pid_t) -> Bool? {
    guard verified[pid] != nil else { return nil }
    return pid == launcher
  }

  func startedHere(_ pid: pid_t) -> Bool {
    taskOwners.contains(pid) && verified[pid] != nil
  }

  private func associateTask() {
    guard let launcher, verified[launcher] != nil else { return }
    taskOwners = Set(verified.keys)
  }

  private func reset() {
    triggered = 0
    showing = false
    field = nil
  }

  // The non-activating launcher reports AXFocused=false even when clicked.
  // On both ordinary keyboard routes its characters can land in the document
  // underneath. Bind only after this session explicitly opened the launcher.
  // No query for AXValue, selected text, app titles or window names.
  func consume(_ stroke: Stroke, command: (Stroke, pid_t) -> Void) -> Bool {
    if stroke.action == .release {
      directed.removeAll()
      taskOwners.removeAll()
      reset()
      return false
    }
    if stroke.action == .keyUp { return directed.remove(stroke.key) != nil }
    guard let pid = launcher, let app = verified[pid] else { return false }
    if stroke.action == .down {
      let bounds = CGDisplayBounds(CGMainDisplayID())
      let point = CGPoint(x: bounds.minX + stroke.x * bounds.width, y: bounds.minY + stroke.y * bounds.height)
      if triggered > 0 {
        if !belongs(point, to: pid) { reset() }
      } else if point.y < bounds.minY + 0.22 * bounds.height, belongs(point, to: pid),
                currentField(pid) != nil {
        associateTask()
        triggered = ProcessInfo.processInfo.systemUptime
      }
      return false
    }
    guard stroke.action == .keyDown, stroke.valid, !app.isTerminated else { return false }
    let flags = CGEventFlags(rawValue: stroke.flags)
    let modifiers: CGEventFlags = [.maskAlternate, .maskControl, .maskCommand, .maskShift, .maskSecondaryFn]
    if stroke.key == 49, flags.intersection(modifiers) == .maskAlternate {
      associateTask()
      let open = triggered > 0 && currentField(pid) != nil
      reset()
      if !open { triggered = ProcessInfo.processInfo.systemUptime }
      return false
    }
    guard triggered > 0 else { return false }
    if stroke.key == 48 && flags.contains(.maskCommand) {
      reset()
      return false
    }
    let type = !(stroke.text?.isEmpty ?? true)
    let selectAll = stroke.key == 0 && flags.intersection(modifiers) == .maskCommand
    let erase = stroke.key == 51 || stroke.key == 117
    let move = stroke.key == 123 || stroke.key == 124
    let targeted = Self.editorCommand(stroke.key, flags: flags)
    guard targeted || selectAll ||
          ((type || erase || move) && flags.intersection([.maskControl, .maskCommand]).isEmpty)
    else { return false }
    if targeted, directed.contains(stroke.key) { return true }
    if stroke.repeated == true, !directed.contains(stroke.key) { return true }
    guard let box = currentField(pid) else {
      // While the launcher is appearing do not type through it. Never replay
      // keystrokes after a focus change or a pause.
      if (!showing && ProcessInfo.processInfo.systemUptime - triggered < 0.85) || panelVisible(pid) {
        directed.insert(stroke.key)
        return true
      }
      reset()
      return false
    }
    directed.insert(stroke.key)
    if targeted {
      // Only the caller's actual key press goes to the validated process.
      // No clipboard access, default button action or foreground retry.
      if stroke.repeated != true, !app.isTerminated, verified[pid] === app {
        if stroke.key == 36 || stroke.key == 76 {
          associateTask()
          if flags.intersection([.maskShift, .maskAlternate, .maskCommand, .maskControl]).isEmpty {
            guard let length = attribute(box, kAXNumberOfCharactersAttribute) as? Int, length > 0 else {
              return true
            }
            if handleReturn(in: box, pid: pid) { return true }
          }
        }
        command(stroke, pid)
      }
      return true
    }
    guard let length = attribute(box, kAXNumberOfCharactersAttribute) as? Int,
          let selection = range(attribute(box,kAXSelectedTextRangeAttribute)),
          valid(selection, length) else { return true }
    if selectAll { _ = select(box, CFRange(location: 0, length: length)); return true }
    if type, let value = stroke.text, !erase && !move {
      guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return true }
      replace(box, with: value)
      return true
    }
    if erase && selection.length != 0 { replace(box, with: ""); return true }
    let left = stroke.key == 51 || stroke.key == 123
    let start = selection.location, end = start + selection.length
    if move && selection.length > 0 && !flags.contains(.maskShift) {
      _ = select(box, CFRange(location: left ? start : end, length: 0))
      return true
    }
    let index = left ? start - 1 : end
    var item: CFTypeRef?
    guard index >= 0, index < length,
          AXUIElementCopyParameterizedAttributeValue(box, kAXRangeForIndexParameterizedAttribute as CFString,
            NSNumber(value: index), &item) == .success, let part = range(item),
          valid(part, length), part.length > 0, part.location <= index, index < part.location + part.length
    else { return true }
    if erase {
      if select(box, part) { replace(box, with: "") }
    } else {
      let next = left ? part.location : part.location + part.length
      let extended = flags.contains(.maskShift)
      _ = select(box, CFRange(location: extended ? min(start, next) : next,
                            length: extended ? max(end, next) - min(start, next) : 0))
    }
    return true
  }

  // Only a single, explicit Return from the owner reaches this action.
  // Never infer a send action from a button's position or its icon.
  private func handleReturn(in box: AXUIElement, pid: pid_t) -> Bool {
    guard let value = attribute(box, kAXWindowAttribute),
          CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
    let window = value as! AXUIElement
    var owner: pid_t = 0
    guard AXUIElementGetPid(window, &owner) == .success, owner == pid else { return true }
    var choices = [AXUIElement]()
    var budget = 64
    let until = ProcessInfo.processInfo.systemUptime + 0.055
    func search(_ node: AXUIElement, _ depth: Int) {
      guard depth < 11, budget > 0, ProcessInfo.processInfo.systemUptime < until,
            let role = attribute(node, kAXRoleAttribute) as? String else { return }
      budget -= 1
      if role == kAXButtonRole {
        for key in [kAXDescriptionAttribute, kAXTitleAttribute] {
          if let label = attribute(node, key) as? String, Self.sendLabel(label) {
            choices.append(node)
            break
          }
        }
      } else if [kAXWindowRole, kAXGroupRole, kAXScrollAreaRole, kAXToolbarRole].contains(role),
                let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children.prefix(32) { search(child, depth + 1) }
      }
    }
    search(window, 0)
    guard !choices.isEmpty else { return false }
    guard choices.count == 1, let button = choices.first, budget > 0,
          ProcessInfo.processInfo.systemUptime < until,
          AXUIElementGetPid(button, &owner) == .success, owner == pid,
          attribute(button, kAXEnabledAttribute) as? Bool == true,
          matches(box, pid), let n = attribute(box, kAXNumberOfCharactersAttribute) as? Int, n > 0
    else { return true }
    // Even a timeout may mean the action ran. Never follow with another event.
    _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
    return true
  }
  static func sendLabel(_ label: String) -> Bool {
    switch label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "send", "send message", "send prompt", "отправить", "отправить сообщение",
         "надіслати", "надіслати повідомлення": return true
    default: return false
    }
  }
  static func editorCommand(_ key: UInt16, flags: CGEventFlags) -> Bool {
    switch key {
    case 36, 76, 53, 48, 125, 126: return true
    case 6, 7, 8, 9: return flags.contains(.maskCommand)
    case 51, 117, 123, 124: return !flags.intersection([.maskControl, .maskCommand, .maskAlternate]).isEmpty
    default: return false
    }
  }
  private func valid(_ r: CFRange, _ n: Int) -> Bool {
    n >= 0 && n <= 1_000_000 && r.location >= 0 && r.location <= n && r.length >= 0 && r.length <= n - r.location
  }
  private func range(_ value: CFTypeRef?) -> CFRange? {
    var r = CFRange()
    guard let value, CFGetTypeID(value) == AXValueGetTypeID(),
          AXValueGetValue(value as! AXValue, .cfRange, &r) else { return nil }
    return r
  }
  private func select(_ target: AXUIElement, _ range: CFRange) -> Bool {
    var r = range
    guard let value = AXValueCreate(.cfRange, &r) else { return false }
    return AXUIElementSetAttributeValue(target, kAXSelectedTextRangeAttribute as CFString, value) == .success
  }
  private func replace(_ target: AXUIElement, with value: String) {
    // A timeout can mean that editing already happened. Never send a
    // duplicate to the foreground application after an ambiguous result.
    _ = AXUIElementSetAttributeValue(target, kAXSelectedTextAttribute as CFString, value as CFString)
  }
  private func attribute(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, key as CFString, &value) == .success else { return nil }
    return value
  }
  private func belongs(_ point: CGPoint, to pid: pid_t) -> Bool {
    var hit: AXUIElement?, owner: pid_t = 0
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.025)
    return AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success &&
       hit.map { AXUIElementGetPid($0, &owner) == .success && owner == pid } == true
  }
  private func matches(_ node: AXUIElement, _ pid: pid_t) -> Bool {
    var owner: pid_t = 0, origin = CGPoint.zero, size = CGSize.zero
    guard AXUIElementGetPid(node, &owner) == .success, owner == pid,
          let point = attribute(node, kAXPositionAttribute), CFGetTypeID(point) == AXValueGetTypeID(),
          let extent = attribute(node, kAXSizeAttribute), CFGetTypeID(extent) == AXValueGetTypeID(),
          AXValueGetValue(point as! AXValue, .cgPoint, &origin),
          AXValueGetValue(extent as! AXValue, .cgSize, &size),
          (70...900).contains(size.width), (12...360).contains(size.height) else { return false }
    let screen = CGDisplayBounds(CGMainDisplayID())
    let box = CGRect(origin: origin, size: size)
    guard box.minY >= screen.minY, box.minY < screen.minY + screen.height * 0.22,
          abs(box.midX - screen.midX) < screen.width * 0.32, screen.contains(box),
          belongs(CGPoint(x: box.midX, y: box.midY), to: pid) else { return false }
    return true
  }
  private func panelVisible(_ pid: pid_t) -> Bool {
    let screen = CGDisplayBounds(CGMainDisplayID())
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
          kCGNullWindowID) as? [[String:Any]] else { return true }
    return list.contains { item in
      guard item[kCGWindowOwnerPID as String] as? pid_t == pid,
            let b = item[kCGWindowBounds as String] as? [String:Double],
            let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"]
      else { return false }
      return w >= 120 && w < screen.width * 0.8 && h >= 30 &&
        y < screen.minY + screen.height * 0.22 && abs(x + w/2 - screen.midX) < screen.width * 0.32
    }
  }
  private func currentField(_ pid: pid_t) -> AXUIElement? {
    if let field, matches(field, pid) { return field }
    field = nil
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.025)
    guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    var matches = [AXUIElement]()
    let deadline = ProcessInfo.processInfo.systemUptime + 0.055
    func inspect(_ node: AXUIElement, depth: Int) {
      guard depth <= 10, ProcessInfo.processInfo.systemUptime < deadline,
            let role = attribute(node, kAXRoleAttribute) as? String else { return }
      if role == kAXTextAreaRole {
        if self.matches(node, pid) { matches.append(node) }
        return
      }
      guard !["AXWebArea", "AXList", "AXOutline", "AXTable", "AXScrollBar"].contains(role),
            let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] else { return }
      for c in children.prefix(25) { inspect(c, depth: depth + 1) }
    }
    for window in windows.prefix(4) { inspect(window, depth: 0) }
    guard matches.count == 1, let node = matches.first else { return nil }
    AXUIElementSetMessagingTimeout(node, 0.025)
    field = node
    showing = true
    return node
  }
}
