import AppKit
import VideoToolbox

final class RemoteWindow: NSWindow {
  var forward: ((NSEvent) -> Bool)?
  var entering = false
  // An app becoming active can receive a visibleFrame proposal (screen minus
  // Dock and menu bar) before AppKit starts the custom Space animation.
  // Keep the very same destination for the window, backing and drawable.
  private(set) var openingFrame: NSRect?
  private var levelBeforeSpace: NSWindow.Level?
  func fixOpeningFrame(on screen: NSScreen) {
    guard entering else { return }
    let safe = screen.safeAreaInsets, f = screen.frame
    let rect = NSRect(x:f.minX + safe.left, y:f.minY + safe.bottom,
                      width:f.width-safe.left-safe.right, height:f.height-safe.top-safe.bottom)
    openingFrame = rect
    // WindowServer draws the local Dock above normal windows until
    // the fullscreen Space owns the display. Bridge just this interval.
    if levelBeforeSpace==nil { levelBeforeSpace=level }
    level=NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.dockWindow))+1)
    super.setFrame(rect, display: false, animate: false)
  }
  func endOpeningFrame() {
    openingFrame=nil
    if let saved=levelBeforeSpace { level=saved;levelBeforeSpace=nil }
  }
  override func setFrame(_ rect: NSRect, display flag: Bool) {
    super.setFrame(openingFrame ?? rect, display: flag)
  }
  override func setFrame(_ rect: NSRect, display flag: Bool, animate: Bool) {
    super.setFrame(openingFrame ?? rect, display:flag,animate:openingFrame == nil && animate)
  }
  override func setFrameOrigin(_ point: NSPoint) {
    super.setFrameOrigin(openingFrame?.origin ?? point)
  }
  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    if let openingFrame { return openingFrame }
    if entering, let screen, frameRect.size == screen.frame.size { return screen.frame }
    return super.constrainFrameRect(frameRect, to: screen)
  }
  func hideControls(_ hidden: Bool) {
    for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      standardWindowButton(button)?.isHidden = hidden
    }
  }
  override func sendEvent(_ event: NSEvent) {
    if forward?(event) != true { super.sendEvent(event) }
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    forward?(event) == true || super.performKeyEquivalent(with: event)
  }
}
final class ClientApp: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
  #if BR_DUPLEX
    private let host=HostApp()
    private let windowCommand=NSMenuItem(title:"",action:#selector(openSession),keyEquivalent:"")
    // Claim the client role on mouse-up, before NSMenu tracking unwinds.
    // Keep the claim through retries, Spaces transitions and cancellation.
    private var choosingPeer=false
    private var permitsSharing:Bool {
      !choosingPeer && window == nil && viewer == nil && !opening && !closing
    }
    private var canStartViewer:Bool {host.canView}
  #else
    private var canStartViewer:Bool {true}
  #endif
  var window: RemoteWindow!, surface: Surface!, viewer: Viewer?
  var notice = NSTextField(labelWithString: "")
  private var resumeControl: NSButton?
  var attempt: Data?, paired = false
  var retries = 0, waitingForPair = false
  var transition = false, down = Set<UInt16>(), buttons = Set<Int>()
  private var composer = KeyComposer()
  private let pointer = PointerStream()
  private let optionSpace = OptionSpace()
  private let motionView = WindowMotion()
  private var acceptsPointer: Bool {
    !opening && !closing && !tracking && !transition && !entrance.active
      && NSApp.isActive && window?.isKeyWindow == true && window?.attachedSheet == nil
      && viewer?.hasFrame == true && viewer?.visible == true && onScreen
  }
  private func updatePointer() {
    let enabled=acceptsPointer
    pointer.setLive(enabled)
    optionSpace.activate(enabled && viewer?.phase == .live)
    viewer?.updateSound()
    if !enabled { motionView.cancel(redraw:viewer?.phase == .live && onScreen) }
  }
  private var modifiers = Set<UInt16>()
  private var observedLayout: String?
  var change: DispatchWorkItem?
  private var visibilityChange: DispatchWorkItem?
  private var screenSleeping = false
  private var sessionInactive = false
  private(set) var item: NSStatusItem!
  private let options = NSMenu()
  private let primary = NSMenuItem(
    title: "Connect to \(ClientPeer.name)", action: #selector(openSession), keyEquivalent: "")
  private let disconnect = NSMenuItem(
    title: "Disconnect", action: #selector(endSession), keyEquivalent: "")
  let command = ConnectionCommand(frame: NSRect(x: 0, y: 0, width: 232, height: 52))
  let disconnectCommand = ConnectionCommand(frame:NSRect(x:0,y:0,width:232,height:30))
  let entrance = Entrance()
  private let stats = ClientStatistics()
  private var opening = false, focusTicket = 0
  private var firstFrame: FirstFrame?
  private var prepared: (epoch: UInt64, id: UInt64, size: Desktop, image: CGImage)?
  private var settledAt = Double.infinity
  private var mountingSpace=false
  private var selectedScreen: NSScreen?
  private var selectedAt = -Double.infinity
  private var wakeIntent = false
  private var activationOwner: pid_t?
  private var keyPrompt: NSAlert?
  private var parked = false
  private var cancelPending = false
  private var pendingPrimary: Bool { opening && !parked }
  private var firstPictureTimer: Timer?
  private var awaitingUnlock = false
  private var savingPair = false
  private let keyOperations = DispatchQueue(label: "BlackRemote.pair", qos: .userInitiated)
  private var attemptID: UInt64 = 0
  private var wakeDeadline: DispatchWorkItem?
  private var dismissedByDeadline = false
  private var closingTimer: DispatchWorkItem?
  private static let canvasColor = NSColor(srgbRed: 0.027, green: 0.030, blue: 0.036, alpha: 1)

  // One budget spans the whole selection, including link retries, a stale
  // video channel or a stalled decoder. It never limits an established session.
  private func cancelFirstPictureTimer() {
    attemptID &+= 1
    firstPictureTimer?.invalidate()
    firstPictureTimer = nil
    wakeDeadline?.cancel()
    wakeDeadline = nil
  }
  private func armFirstPictureTimer() {
    cancelFirstPictureTimer()
    guard !awaitingUnlock else { return }
    let ticket = attemptID
    let timer = Timer(timeInterval: 10, repeats: false) { [weak self] _ in
      guard let self, self.attemptID == ticket, self.pendingPrimary,
            self.keyPrompt == nil, !self.closing else { return }
      self.stats?.write("firstPictureTimeout")
      self.cancelSelection()
    }
    firstPictureTimer = timer
    RunLoop.main.add(timer, forMode: .common)
  }
  private func cancelSelection() {
    // Do not let a release in a menu already under the pointer start a
    // fresh attempt after the previous one has expired.
    if tracking { dismissedByDeadline = true }
    if window != nil { endSession() }
    else {
      #if BR_DUPLEX
        choosingPeer=false
      #endif
      focusTicket += 1
      cancelFirstPictureTimer()
      entrance.cancel()
      refreshMenu()
    }
    if tracking { options.cancelTrackingWithoutAnimation() }
  }
  private var enteringScreen: NSScreen? {
    NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
      ?? NSScreen.screens.first
  }
  private var tracking = false, closing = false, resumePending = false
  let waves = Waves()
  private var origin: CGFloat = 0.78

  func applicationDidFinishLaunching(_ n: Notification) {
    let menu = NSMenu()
    let appMenu = NSMenu()
    let header = NSMenuItem()
    menu.addItem(header)
    header.submenu = appMenu
    let edit = NSMenu(title: "Edit")
    let editHeader = NSMenuItem()
    menu.addItem(editHeader)
    editHeader.submenu = edit
    edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
    edit.addItem(
      withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    #if BR_DUPLEX
      windowCommand.target=self
      appMenu.addItem(windowCommand)
      appMenu.addItem(.separator())
    #endif
    appMenu.addItem(
      withTitle: "Quit Black Remote", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    NSApp.mainMenu = menu
    pointer.eligible = { [weak self] in self?.acceptsPointer == true }
    optionSpace.deliver = { [weak self] pressed,flags in
      guard let self,self.acceptsPointer,let viewer=self.viewer,viewer.phase == .live else{return false}
      self.pointer.barrier()
      self.composer.reset()
      let mask=flags.intersection([.maskAlternate,.maskAlphaShift])
      let event=Stroke(action:pressed ? .keyDown:.keyUp,key:49,flags:mask.rawValue)
      if viewer.input(event) != nil {
        if pressed {self.down.insert(49)} else {self.down.remove(49)}
      }
      // A stale connection must not trigger the local application.
      return true
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(spaceChanged),
      name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                 NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                 NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(workspaceChanged), name: name, object: nil)
    }
    DistributedNotificationCenter.default().addObserver(
      self, selector:#selector(sourceDidChange), name:KeyboardSource.changed, object:nil)
    // AppKit owns mouse-down, drag tracking, release and cancellation in this menu.
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    StatusGlyph.install(on: item, host: false)
    options.delegate = self
    options.autoenablesItems = false
    #if !GEOMETRY_TEST
      DesktopGPU.warm()
      entrance.warm()
      // Query support while idle. A decoder is still created exclusively
      // from the format description in the authenticated first frame.
      DispatchQueue.global(qos:.utility).async {
        _ = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
      }
    #endif
    entrance.eventTiming = { [weak self] mark in self?.stats?.write(mark) }
    entrance.finished = { [weak self] in self?.afterGesture() }
    primary.view = command
    options.minimumWidth = 232
    command.perform = { [weak self] in
      guard let self, !self.closing, !self.dismissedByDeadline else { return }
      let cancel = self.cancelPending
      if cancel {
        // Invalidate the attempt before closing native menu tracking. A decoded
        // frame or a reply already queued on the main thread cannot win this race.
        self.cancelSelection()
        return
      }
      if self.window == nil || self.parked {
        guard self.beginGesture(self.command.activationPoint) else {return}
      }
      let target = self.window, intent = self.focusTicket
      self.options.cancelTrackingWithoutAnimation()
      DispatchQueue.main.async { [weak self, target] in
        guard let self, self.focusTicket == intent, self.window === target else { return }
        self.performPrimary()
      }
    }
    // Use the same tracking path on another Space, where ordinary NSMenuItem
    // mouse-up sometimes only dismissed the menu of this accessory application.
    disconnectCommand.compact = true
    disconnectCommand.update(disconnect.title,active:false)
    disconnect.view=disconnectCommand
    disconnectCommand.perform = { [weak self] in
      guard let self, let existing = self.window, !self.closing else {return}
      self.options.cancelTrackingWithoutAnimation()
      DispatchQueue.main.async { [weak self, weak existing] in
        guard let self, let existing, self.window === existing else {return}
        self.endSession()
      }
    }
    for command in [primary, disconnect] {
      command.target = self
      options.addItem(command)
    }
    #if BR_DUPLEX
      host.install(in:options,item:item,mayHost:{ [weak self] in
        self?.permitsSharing == true
      },changed:{ [weak self] in self?.refreshMenu() })
    #endif
    options.addItem(.separator())
    options.addItem(
      withTitle: "Quit Black Remote", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    ).target = NSApp
    item.menu = options
    refreshMenu()
    #if GEOMETRY_TEST || PAIR_VIEW_TEST
      options.performActionForItem(at: 0)
    #elseif MENU_TEST
      MenuTest.run(self)
    #endif
  }

  private func beginGesture(_ point: NSPoint) -> Bool {
    guard window != nil || canStartViewer else {return false}
    guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? enteringScreen
    else {return false}
    #if BR_DUPLEX
      choosingPeer=true
    #endif
    selectedScreen = screen
    selectedAt = now()
    cancelFirstPictureTimer()
    wakeIntent = true
    activationOwner = NSWorkspace.shared.frontmostApplication?.processIdentifier
    origin = CGFloat(PassageMoment.origin(point, in: screen.frame).x)
    entrance.start(on: screen, point: point)
    stats?.write("connect")
    return true
  }
  private func refreshMenu() {
    // Keep the action under the pointer stable for the entire tracking gesture.
    guard !tracking else { return }
    let open = window != nil
    cancelPending = pendingPrimary
    let show = open && !pendingPrimary
    #if BR_DUPLEX
      host.refreshSharingMenu()
    #endif
    primary.title = cancelPending ? "Cancel" : show ? "Show \(ClientPeer.name)" : "Connect to \(ClientPeer.name)"
    primary.isHidden = !open && !canStartViewer
    primary.isEnabled = !closing && !primary.isHidden
    #if BR_DUPLEX
      // The app menu must also be usable when the full-screen Space is
      // active and hides status items until the menu bar is revealed.
      let canEnd = open && !cancelPending
      windowCommand.title=canEnd ? "Disconnect" : primary.title
      windowCommand.action=canEnd ? #selector(endSession) : #selector(openSession)
      windowCommand.isHidden = closing || (!open && !canStartViewer)
    #endif
    disconnect.isHidden = !open || closing || cancelPending
    disconnect.title = "Disconnect"
    disconnectCommand.update(disconnect.title, active: false)
    command.update(primary.title, active: show, cancel: cancelPending)
    if !primary.isHidden {
      item.button?.toolTip = !notice.stringValue.isEmpty ? notice.stringValue
        : cancelPending ? "Connecting to \(ClientPeer.name)" : "Black Remote"
    }
  }
  func menuWillOpen(_ menu: NSMenu) {
    dismissedByDeadline = false
    #if BR_DUPLEX
      host.refreshPermissions()
    #endif
    refreshMenu()
    tracking = true
    releaseInput()
    if !primary.isHidden && primary.isEnabled {command.begin()}
    if !disconnect.isHidden { disconnectCommand.begin() }
    if !primary.isHidden,window == nil || parked,let screen=enteringScreen {entrance.prime(screen)}
  }
  func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
    command.selected = item === primary
    disconnectCommand.selected = item === disconnect
  }
  func menuDidClose(_ menu: NSMenu) {
    tracking = false
    command.end()
    disconnectCommand.end()
    updatePointer()
    entrance.unprime()
    refreshMenu()
    DispatchQueue.main.async { [weak self] in self?.afterGesture() }
  }

  private func bringForward(_ target: RemoteWindow) {
    // A menu-bar agent may not own the active Space at mouse-up. Wait for
    // tracking to unwind, then ask macOS to activate the existing window.
    focusTicket += 1
    let ticket = focusTicket
    for delay in [0.0, 0.16, 0.46, 0.92] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak target] in
        guard let self, let target, self.window === target, self.focusTicket == ticket,
          !self.closing, !self.opening, !self.transition
        else { return }
        if delay > 0 && target.isOnActiveSpace && target.isKeyWindow && self.onScreen {
          self.updateVisibility()
          return
        }
        if NSApp.isHidden { NSApp.unhide(nil) }
        _ = NSRunningApplication.current.activate(options: [])
        NSApp.activate(ignoringOtherApps: true)
        target.makeKeyAndOrderFront(nil)
        target.attachedSheet?.makeKeyAndOrderFront(nil)
        if !target.styleMask.contains(.fullScreen) && target.attachedSheet == nil {
          self.fullscreen()
        }
        self.updateVisibility()
      }
    }
  }
  @objc func openSession() {
    guard !closing else { return }
    guard !tracking || !dismissedByDeadline else { return }
    if cancelPending { cancelSelection(); return }
    #if !GEOMETRY_TEST
      if window == nil || parked {
        guard beginGesture(NSEvent.mouseLocation) else {return}
      }
    #endif
    performPrimary()
  }
  private func performPrimary() {
    guard !closing else { return }
    #if BR_DUPLEX
      defer {choosingPeer=false}
    #endif
    if let window {
      if parked {
        if let screen = selectedScreen {
          window.setFrame(screen.frame, display: false, animate: false)
          if let g = geometry, g.valid { viewer?.geometry(g) }
        }
        parked = false
        armFirstPictureTimer()
        viewer?.setVisible(true)
        refreshMenu()
      } else if opening {
        if awaitingUnlock { presentIfReady() } else { wakeFromGesture() }
      } else {
        stats?.write("show")
        bringForward(window)
      }
      return
    }
    guard canStartViewer,let screen = selectedScreen ?? enteringScreen else {
      entrance.cancel()
      return
    }
    #if !GEOMETRY_TEST
      opening = true
    #endif
    notice = NSTextField(labelWithString: "")
    window = RemoteWindow(
      contentRect: NSRect(origin: .zero, size: screen.frame.size),
      styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
      backing: .buffered, defer: false, screen: screen)
    window.title = "Black Remote"
    window.tabbingMode = .disallowed
    window.titlebarSeparatorStyle = .none
    window.entering = opening
    window.isRestorable = false
    if opening {
      window.hideControls(true)
      window.setFrame(screen.frame, display: false, animate: false)
    }
    window.animationBehavior = .none
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.collectionBehavior = [.fullScreenPrimary, .moveToActiveSpace]
    window.isOpaque = false
    window.hasShadow = false
    // The only visible layer during connection is Light on the existing
    // desktop. This window remains ordered out until a complete GPU image.
    window.backgroundColor = .clear
    window.isReleasedWhenClosed = false
    window.acceptsMouseMovedEvents = true
    window.delegate = self
    let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
    window.contentView = root
    surface = Surface(frame: root.bounds)
    surface.autoresizingMask = [.width, .height]
    root.addSubview(surface)
    notice.textColor = .white
    notice.isHidden = true
    notice.font = .systemFont(ofSize: 18, weight: .medium)
    notice.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(notice)
    NSLayoutConstraint.activate([
      notice.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      notice.centerYAnchor.constraint(equalTo: root.centerYAnchor),
    ])
    // Ownership is still connected. A paused viewer has exactly one
    // action, and must not expose a cached frame from the previous owner.
    let resume = NSButton(title: "Resume", target: self, action: #selector(resumeViewer(_:)))
    resume.appearance = NSAppearance(named: .darkAqua)
    resume.controlSize = .large
    resume.isHidden = true
    resume.translatesAutoresizingMaskIntoConstraints = false
    resume.setAccessibilityLabel("Resume \(ClientPeer.name)")
    root.addSubview(resume)
    NSLayoutConstraint.activate([
      resume.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      resume.centerYAnchor.constraint(equalTo: root.centerYAnchor)
    ])
    resumeControl = resume
    window.forward = { [weak self] in self?.forward($0) ?? false }
    motionView.attach(surface)
    motionView.diagnostic = { [weak self] event in
      self?.stats?.write(event,self?.viewer)
    }
    motionView.eligible = { [weak self] epoch in
      guard let self else {return false}
      return self.acceptsPointer && self.viewer?.epoch==epoch && self.viewer?.phase == .live
    }
    motionView.renewGrip = { [weak self] epoch,press in
      self?.viewer?.visualGrip(epoch:epoch,press:press)==true
    }
    if let stats {
      surface.sample=stats.presentation
      surface.discarded=stats.discarded
    }
    surface.presented = { [weak self, weak surface] e, id, time in
      guard let self, let surface, self.surface === surface, !self.opening, !self.closing,
            let client = self.viewer, client.epoch == e else { return }
      // A Space becoming visible, a decoder callback, and a successful
      // presentation are different events. Only the third can lift the fade.
      if surface.pendingReveal && !self.onScreen { return }
      client.displayed(e, id: id)
      if client.hasFrame && client.visible && client.phase == .live { surface.revealFreshFrame() }
      if self.mountingSpace, client.hasFrame, client.visible, client.phase == .live,
          self.entrance.primaryReady(id) {
        self.enterMountedSpace(confirmed:true)
        return
      }
      self.retireFirstFrame(id:id, at: time)
    }
    surface.resize = { [weak self] in self?.sizeChanged() }
    waves.refract = { [weak surface] m in surface?.refract(m) }
    refreshMenu()
    surface.reflow()
    #if GEOMETRY_TEST
      NSApp.activate(ignoringOtherApps: true)
      window.makeKeyAndOrderFront(nil)
      GeometryTest.run(self)
    #else
      // The normal window remains ordered out and cannot activate the app
      // during DNS, TLS, decoder startup, cancellation or a refused connection.
      #if PAIR_VIEW_TEST
        requestKey()
      #elseif MENU_TEST
        MenuTest.connect(self)
      #else
        let owner = window!
        // System authentication time is outside the network budget.
        keyOperations.async { [weak self, weak owner] in
          let result = Result { try Pair.current() }
          DispatchQueue.main.async {
            guard let self, let owner, self.window === owner, self.opening, !self.closing else { return }
            switch result {
            case .success(let key?):
              self.connect(key, known: true)
            case .success(nil): self.requestKey()
            case .failure: self.endSession()
            }
          }
        }
      #endif
    #endif
  }
  @objc private func resumeViewer(_ sender: NSButton) {
    guard sender === resumeControl, !sender.isHidden, let window, sender.window === window,
          !opening, !closing, !tracking, !transition, !entrance.active, onScreen,
          window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil,
          let viewer else { return }
    if viewer.phase == .local {
      viewer.requestControl()
    } else if let url = viewer.screenSharingURL {
      let app = URL(fileURLWithPath: "/System/Applications/Utilities/Screen Sharing.app")
      guard Bundle(url: app)?.bundleIdentifier == "com.apple.ScreenSharing" else {
        NSSound.beep()
        return
      }
      NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) { _, error in
        if error != nil { DispatchQueue.main.async { NSSound.beep() } }
      }
    }
  }

  private func wakeFromGesture() {
    guard opening, !parked, let viewer, viewer.phase == .local else { return }
    let recent = wakeIntent && now() - selectedAt < 0.6
    wakeIntent = false
    // A fresh selection of Connect can reclaim a paused host. Network retries,
    // expired selections and the first local click never become remote input.
    guard recent, mayActivate else { cancelSelection(); return }
    // Never resend a rejected wake later. Black may still be in physical use.
    viewer.requestControl()
    let ticket = attemptID
    let job = DispatchWorkItem { [weak self, weak viewer] in
      guard let self, let viewer, self.viewer === viewer, self.attemptID == ticket,
            self.pendingPrimary, viewer.phase == .local else { return }
      self.cancelSelection()
    }
    wakeDeadline?.cancel()
    wakeDeadline = job
    DispatchQueue.main.asyncAfter(deadline: .now()+1.35, execute: job)
    refreshMenu()
  }

  private func afterGesture() {
    guard !closing, !tracking else { return }
    if waitingForPair { requestKey() } else { presentIfReady() }
  }
  private func presentIfReady() {
    if awaitingUnlock, pendingPrimary, !tracking, !closing, !savingPair, keyPrompt == nil,
       let viewer, viewer.visible, viewer.phase == .locked || viewer.phase == .local {
      entrance.cancel()
      showPrepared(nil, size: viewer.screen)
      return
    }
    guard opening, !parked, !closing, !tracking, !savingPair, keyPrompt == nil,
      let window, let viewer, viewer.visible, viewer.phase == .live, viewer.epoch != 0,
      let surface else { return }
    let size = viewer.screen
    // Decode and render while the light is moving. Once the GPU has supplied
    // an image, wait for the edge receipt without copying every video frame.
    if let p = prepared, p.epoch == viewer.epoch, p.size == size {
      if entrance.active { return }
      stats?.write("backingRefresh")
      // A Space snapshot may briefly expose the application backing.
      // Never put the original, older splash image behind a live frame.
      if p.id == surface.latestFrameID {
        showPrepared(p.image, size: size)
        return
      }
    }
    prepared = nil
    surface.prepareFirst(size) { [weak self, weak viewer, weak window, weak surface] epoch, id, image in
      guard let self, let window, self.window === window, let viewer, self.viewer === viewer,
            let surface, self.surface === surface, self.opening, !self.parked, !self.closing,
            !self.tracking, viewer.visible, viewer.epoch == epoch, viewer.phase == .live else { return }
      guard size == viewer.screen else { self.presentIfReady(); return }
      guard let image else { self.endSession(); return }
      if self.entrance.active {
        guard self.mayActivate else { self.park(); return }
        self.prepared = (epoch, id, size, image)
        self.stats?.write("imageReady")
        if let screen=self.selectedScreen {self.stats?.traceOpening(on:screen)}
        self.entrance.note(.image)
        if let screen=self.selectedScreen, self.opening, !self.parked,
           !self.screenSleeping, !self.sessionInactive {
          self.entrance.revealImage(image,on:screen)
          if let frame=surface.sourceImage,let number=surface.latestFrameID {
            self.entrance.updateImage(frame,id:number)
          }
        }
      } else {
        // A moving desktop advanced during the sweep. Hand off the newest
        // completed image, without starving activation on a 60 Hz source.
        self.showPrepared(image, size: size)
      }
    }
  }
  private var mayActivate: Bool {
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let switched = front != nil && activationOwner != nil
      && front != activationOwner && front != getpid() && activationOwner != getpid()
    return now() - selectedAt <= 5 && !switched
  }
  private func showPrepared(_ image: CGImage?, size: Desktop) {
    guard opening, !tracking, !closing, !parked, !entrance.active, let window, let surface,
          let viewer, viewer.visible else { return }
    if image == nil {
      guard awaitingUnlock, viewer.phase == .locked || viewer.phase == .local else { return }
    } else if viewer.phase != .live { return }
    guard mayActivate else { park(); return }
    stats?.write("mountBegin")
    prepared = nil
    cancelFirstPictureTimer()
    opening = false
    settledAt = .infinity
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if let screen = selectedScreen ?? window.screen { window.fixOpeningFrame(on:screen) }
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = Self.canvasColor
    window.isOpaque = true
    window.contentView?.wantsLayer = true
    window.contentView?.layer?.backgroundColor = Self.canvasColor.cgColor
    if let image {
      firstFrame = FirstFrame(image, below: surface, scale: size.scale)
    } else {
      window.entering = false
      window.endOpeningFrame()
      updateSessionAction(viewer.phase)
    }
    CATransaction.commit()
    mountingSpace=entrance.canBridge
    transition=mountingSpace
    refreshMenu()
    selectedScreen = nil
    window.contentView?.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    if NSApp.isHidden { NSApp.unhide(nil) }
    // One foreground request, after the final size and image are ready.
    // The old code activated the same app twice in the same event loop.
    stats?.write("activateBegin")
    if !NSApp.isActive {NSApp.activate()}
    stats?.write("orderBegin")
    window.makeKeyAndOrderFront(nil)
    stats?.write("orderEnd")
    surface.settle()
    // Swap surfaces on this desktop, then let AppKit move just one live
    // window into the new Space. A separate stationary panel can reappear
    // with its older snapshot during the Space change.
    CATransaction.flush()
    entrance.handoff()
    if mountingSpace {
      let ticket=attemptID
      DispatchQueue.main.asyncAfter(deadline:.now()+0.16) { [weak self,weak window] in
        guard let self,let window,self.window === window,self.attemptID==ticket,self.mountingSpace else{return}
        self.enterMountedSpace(confirmed:false)
      }
    } else {fullscreen()}
  }
  private func enterMountedSpace(confirmed:Bool) {
    guard mountingSpace, !closing, window != nil else{return}
    mountingSpace=false
    entrance.endBridge()
    CATransaction.flush()
    transition=false
    guard !screenSleeping,!sessionInactive,!NSApp.isHidden,
          window?.isOnActiveSpace==true,viewer?.visible==true else {
      window?.endOpeningFrame()
      if awaitingUnlock {
        window?.entering = false
        updateVisibility()
        return
      }
      endSession()
      return
    }
    stats?.write(confirmed ? "primaryVisible":"primaryFallback", viewer)
    fullscreen()
  }
  private func park() {
    guard opening, !parked, !closing, let viewer else { return }
    cancelFirstPictureTimer()
    parked = true
    wakeIntent = false
    entrance.cancel()
    viewer.setVisible(false)
    refreshMenu()
  }
  private func discardFirstFrame() {
    prepared = nil
    firstFrame?.discard()
    firstFrame = nil
  }
  private func retireFirstFrame(id:UInt64,at time: Double) {
    guard firstFrame != nil, !transition, !opening, time >= settledAt, viewer?.hasFrame == true,
          surface.presentedSize == surface.metal.drawableSize,
          !surface.presentedRect.isEmpty else { return }
    guard entrance.displayed(id) else {return}
    discardFirstFrame()
  }
  func fullscreen() {
    if let window, !opening, !closing, !transition && !window.styleMask.contains(.fullScreen) {
      transition = true
      if window.entering {stats?.write("spaceBegin")}
      window.toggleFullScreen(nil)
      if window.entering {stats?.write("spaceRequested")}
    }
  }
  private func resetRejectedCode() {
    guard window != nil, !closing, window.attachedSheet == nil else { return }
    let wasOpening = opening
    stopViewer()
    opening = wasOpening
    requestKey()
  }
  func requestKey() {
    guard let window, !closing else { return }
    if opening { cancelFirstPictureTimer(); entrance.cancel() }
    guard !transition, !tracking else {
      waitingForPair = true
      return
    }
    guard window.attachedSheet == nil, keyPrompt == nil else { return }
    waitingForPair = false
    let alert = NSAlert()
    alert.icon = NSApp.applicationIconImage
    alert.messageText = "Enter the code from \(ClientPeer.name)"
    let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 355, height: 26))
    field.placeholderString = "Pairing code"
    alert.accessoryView = field
    alert.addButton(withTitle: "Connect")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    #if PAIR_VIEW_TEST
      PairPreview.render(self, alert, field)
    #endif
    keyPrompt = alert
    let reply: (NSApplication.ModalResponse) -> Void = { [weak self, weak window] answer in
      defer { field.stringValue = "" }
      guard let self, let window, self.window === window, !self.closing else { return }
      self.keyPrompt = nil
      if answer != .alertFirstButtonReturn {
        self.endSession()
        return
      }
      guard
        let key = Data(
          base64Encoded: field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
        key.count == 32
      else {
        self.requestKey()
        return
      }
      field.stringValue = ""
      self.selectedAt = now()
      self.activationOwner = NSWorkspace.shared.frontmostApplication?.processIdentifier
      self.wakeIntent = true
      self.connect(key, known: false)
    }
    if opening {
      // First pairing only. Never order an empty remote window to host a sheet.
      NSApp.activate(ignoringOtherApps: true)
      let answer = alert.runModal()
      alert.window.orderOut(nil)
      DispatchQueue.main.async { reply(answer) }
    } else {
      alert.beginSheetModal(for: window, completionHandler: reply)
    }
  }
  func connect(_ k: Data, known: Bool) {
    guard canStartViewer, let d = geometry, d.valid else { endSession(); return }
    attempt = known ? nil : k
    paired = known
    #if MENU_TEST
      let route = Route.test
    #elseif BR_DUPLEX
      let route = Route.outgoing
    #else
      let route = Route.production
    #endif
    if pendingPrimary { armFirstPictureTimer() }
    let client = Viewer(route: route, key: k, screen: d)
    viewer = client
    stats?.attach(client)
    refreshMenu()
    client.connectionStage = { [weak self, weak client] stage in
      guard let self, let client, self.viewer === client, self.opening,
            !self.parked, !self.closing else { return }
      self.entrance.note(stage)
    }
    client.changed = { [weak self, weak client] phase in
      guard let self, let client, self.viewer === client, !self.closing else { return }
      self.changed(phase)
    }
    client.paired = { [weak self, weak client] in
      guard let self, let client, self.viewer === client, !self.savingPair else { return }
      guard let k = self.attempt else { self.paired = true; return }
      self.attempt = nil
      self.savingPair = true
      client.waitingForKeychain = true
      self.cancelFirstPictureTimer()
      self.keyOperations.async { [weak self, weak client] in
        guard client != nil else { return }
        let saved = Pair.save(k)
        DispatchQueue.main.async {
          guard let self, let client, self.viewer === client, !self.closing else { return }
          self.savingPair = false
          client.waitingForKeychain = false
          guard saved else { self.endSession(); return }
          self.paired = true
          if self.pendingPrimary {
            self.armFirstPictureTimer()
            self.presentIfReady()
          }
        }
      }
    }
    client.gripping = { [weak self,weak client] in
      guard let self, let client, self.viewer === client else {return false}
      return self.acceptsPointer && self.buttons == [0] && self.down.isEmpty &&
        self.modifiers.isEmpty && NSEvent.pressedMouseButtons == 1
    }
    client.windowCandidate = { [weak self, weak client] epoch,id,box in
      guard let self, let client, self.viewer === client else {return}
      self.motionView.prepare(epoch,id,box)
    }
    client.windowConfirmed = { [weak self, weak client] epoch,id,box in
      guard let self, let client, self.viewer === client else {return}
      self.motionView.confirm(epoch,id,box)
    }
    client.windowInvalidated = { [weak self, weak client] epoch,id in
      guard let self, let client, self.viewer === client else { return }
      self.motionView.invalidateProjection(epoch,id)
    }
    client.windowLanding = { [weak self, weak client] epoch,id,enabled,stamp in
      guard let self,let client,self.viewer === client else {return}
      self.motionView.landing(epoch,id,enabled,stamp)
    }
    surface.scrollMeter=client.scrollMeter
    surface.mayScroll = { [weak self, weak client] in
      guard let self,let client,self.viewer === client,client.mayScroll else {return false}
      return self.acceptsPointer && self.buttons.isEmpty
    }
    client.scrollMeter?.redraw = { [weak self,weak client] in
      guard let self,let client,self.viewer === client,client.mayScroll,!self.closing,
            !self.opening,!self.transition else {return}
      self.surface?.redrawScroll()
    }
    client.decoded = { [weak self, weak client] pixel, epoch, id in
      guard let self, let client, self.viewer === client, client.visible,
        client.epoch == epoch, client.phase == .live, !self.closing else { return }
      self.surface.interactive = client.interactive
      if !self.screenSleeping && !self.sessionInactive {
        self.entrance.updateImage(pixel,id:id)
      }
      if self.motionView.offer(pixel,epoch:epoch,id:id,afterInput:client.deliveredInput,
                               captured:client.deliveredCapture) {return}
      self.surface.drawFrame(pixel, epoch, id)
      if self.opening { self.presentIfReady() }
    }
    client.diagnostic = { [weak self, weak client] event in self?.stats?.write(event, client) }
    client.resetKeys = { [weak self, weak client] in
      guard let self, let client, self.viewer === client else { return }
      self.forgetInput()
      self.updatePointer()
    }
    client.refreshing = { [weak self, weak client] in
      guard let self, let client, self.viewer === client else { return }
      self.entrance.endBridge()
      if self.opening {
        self.prepared = nil
        self.entrance.note(.stream)
      }
      self.surface.freeze()
      self.forgetInput()
    }
    #if BR_DUPLEX
      client.soundFocused = { [weak self,weak client] in
        guard let self,let client,self.viewer === client else{return false}
        // The opening window can become key twice while AppKit mounts its
        // Space. Publish audio once the real viewer has settled. Revocation
        // on resign, lock, disconnect or ownership change is immediate.
        return !self.closing && !self.opening && !self.parked && !self.transition &&
               !self.mountingSpace && self.window?.entering==false &&
               CACurrentMediaTime()-self.settledAt>=0.18 && NSApp.isActive &&
               self.window?.isKeyWindow==true && self.onScreen
      }
    #endif
    client.start()
    updateVisibility()
  }
  private func updateSessionAction(_ phase: Phase) {
    let login = phase == .locked && viewer?.screenSharingURL != nil
    let title = login ? "Unlock \(ClientPeer.name)…" : "Resume"
    resumeControl?.title = title
    resumeControl?.setAccessibilityLabel(login ? title : "Resume \(ClientPeer.name)")
    resumeControl?.isHidden = opening || closing || (!login && phase != .local)
    notice.isHidden = phase != .locked || login || opening || closing
  }
  func changed(_ phase: Phase) {
    stats?.write(phase.rawValue, viewer)
    if phase != .live {
      if opening && !parked {
        entrance.note(phase == .starting && viewer?.phase == .live ? .stream : .retry)
      } else if !opening {
        entrance.cancel()
      }
      forgetInput()
      // Only an already visible session may retain its last image through
      // transient network loss. Ownership, lock and visibility always redact it.
      if !opening && (phase == .offline || phase == .starting) {
        surface.freeze()
      } else {
        discardFirstFrame()
        surface.blank(fadeOnReturn: !opening && phase == .background)
      }
    }
    if phase != .local {
      wakeDeadline?.cancel()
      wakeDeadline = nil
      wakeIntent = false
    }
    if phase == .denied {
      cancelSelection()
      return
    }
    // Never substitute a system-coloured content view during an occlusion
    // change. Pause and lock are intentionally redacted in the same dark Space.
    updateSessionAction(phase)
    switch phase {
    case .starting:
      if !opening, resumePending, let screen = window?.screen {
        waves.play(on: screen, anchor: origin, waiting: true)
        resumePending = false
      }
      notice.stringValue = ""
    case .background:
      waves.cancel()
      notice.stringValue = ""
    case .offline:
      waves.cancel()
      notice.stringValue = viewer?.paused == true ? "Paused on \(ClientPeer.name)" : ""
      // Only a rejected TLS handshake clears an attempted code. Keep the
      // previous Keychain entry until its replacement authenticates.
      if let viewer, viewer.authenticationFailures >= (paired ? 3 : 1) {
        DispatchQueue.main.async { [weak self, weak viewer] in
          guard let self, let viewer, self.viewer === viewer, viewer.phase == .offline else {
            return
          }
          self.resetRejectedCode()
        }
      }
    case .local:
      resumePending = !opening
      waves.cancel()
      if pendingPrimary {
        if awaitingUnlock { presentIfReady(); return }
        wakeFromGesture()
        return
      }
      notice.stringValue = "Paused on \(ClientPeer.name)"
    case .locked:
      awaitingUnlock = true
      cancelFirstPictureTimer()
      entrance.cancel()
      prepared = nil
      waves.cancel()
      notice.stringValue = "\(ClientPeer.name) is locked"
      if pendingPrimary { presentIfReady() }
    case .denied:
      waves.cancel()
      notice.stringValue = "Sharing stopped"
    case .live:
      awaitingUnlock = false
      updatePointer()
      sourceDidChange()
      waves.ready()
      notice.stringValue = ""
    }
    refreshMenu()
  }
  var geometry: Desktop? {
    guard let window, let screen = selectedScreen ?? window.screen ?? NSScreen.main else { return nil }
    let s = screen.backingScaleFactor
    // Native fullscreen may exclude the camera strip. Do not request the panel behind it.
    let safe = screen.safeAreaInsets
    var size = CGSize(
      width: screen.frame.width - safe.left - safe.right,
      height: screen.frame.height - safe.top - safe.bottom)
    if !transition && window.styleMask.contains(.fullScreen) && surface.bounds.width > 0 {
      size = surface.bounds.size
    }
    return Desktop(
      w: Int((size.width * s).rounded()), h: Int((size.height * s).rounded()), scale: s)
  }
  func sizeChanged() {
    change?.cancel()
    let job = DispatchWorkItem { [weak self] in
      guard let self, !self.transition, let size = self.geometry else { return }
      if let old = self.viewer?.screen, old.scale == size.scale, abs(old.w - size.w) <= 2,
        abs(old.h - size.h) <= 2
      {
        return
      }
      self.pointer.setLive(false)
      self.viewer?.geometry(size)
    }
    change = job
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: job)
  }
  func finishSpace() {
    transition = false
    window?.endOpeningFrame()
    window?.entering = false
    if closing {
      closeWindow()
      return
    }
    settledAt = CACurrentMediaTime()
    surface?.settle()
    updateVisibility()
    sizeChanged()
    window?.hideControls(false)
    window?.collectionBehavior = [.fullScreenPrimary]
    if waitingForPair {
      DispatchQueue.main.async { [weak self, weak window] in
        guard let self, let window, self.window === window, self.waitingForPair else { return }
        self.requestKey()
      }
    }
  }
  #if MENU_TEST
    var customEntries = 0
  #endif
  func customWindowsToEnterFullScreen(for window: NSWindow) -> [NSWindow]? {
    guard window === self.window, self.window?.entering == true, firstFrame != nil else { return nil }
    return [window]
  }
  func window(_ window: NSWindow, startCustomAnimationToEnterFullScreenWithDuration duration: TimeInterval) {
    guard window === self.window, let screen = window.screen else { return }
    stats?.write("spaceAnimation")
    #if MENU_TEST
      customEntries += 1
    #endif
    // Keep this window fixed as WindowServer changes the underlying Space.
    // The decoded backing stays beneath the live surface across reparenting.
    let safe = screen.safeAreaInsets
    let rect = NSRect(x:screen.frame.minX + safe.left, y:screen.frame.minY + safe.bottom,
      width:screen.frame.width - safe.left - safe.right,
      height:screen.frame.height - safe.top - safe.bottom)
    NSAnimationContext.runAnimationGroup { context in
      context.duration = 0
      context.allowsImplicitAnimation = false
      window.setFrame(rect, display: true, animate: false)
      window.contentView?.layoutSubtreeIfNeeded()
      surface?.settle()
    }
    stats?.write("spaceSet")
  }
  func windowDidEnterFullScreen(_ n: Notification) {
    stats?.write("fullscreen", viewer)
    retries = 0
    finishSpace()
  }
  func windowWillExitFullScreen(_ n: Notification) {
    transition = true
    releaseInput()
  }
  func windowWillEnterFullScreen(_ n: Notification) {
    transition = true
    pointer.setLive(false)
  }
  func windowDidExitFullScreen(_ n: Notification) { finishSpace() }
  func windowDidFailToEnterFullScreen(_ window: NSWindow) {
    (window as? RemoteWindow)?.endOpeningFrame()
    guard !closing, retries < 2 else {
      finishSpace()
      return
    }
    retries += 1
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35 * Double(retries)) { [weak self] in
      guard let self, self.window === window, self.transition else { return }
      self.transition = false
      if self.closing || window.styleMask.contains(.fullScreen) {
        self.finishSpace()
      } else {
        self.fullscreen()
      }
    }
  }
  func windowDidChangeScreen(_ n: Notification) {
    surface?.reflow()
    updateVisibility()
    sizeChanged()
  }
  func windowDidResize(_ n: Notification) {
    if let window, window.openingFrame != nil {
      let r = window.frame
      stats?.write("entryResize_\(Int(r.width))x\(Int(r.height))_\(Int(surface.bounds.width))x\(Int(surface.bounds.height))")
    }
    pointer.reset()
    surface?.reflow()
  }
  func windowDidBecomeKey(_ n: Notification) {
    if window?.entering == true {stats?.write("windowKey")}
    sourceDidChange()
    if !mountingSpace {surface?.settle()}
    updateVisibility()
  }
  func windowDidChangeOcclusionState(_ n: Notification) {
    updateVisibility()
    if !mountingSpace && window?.occlusionState.contains(.visible) == true { surface?.settle() }
  }
  @objc private func workspaceChanged(_ n: Notification) {
    switch n.name {
    case NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification:
      screenSleeping = true
    case NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification:
      screenSleeping = false
    case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
    case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
    default: return
    }
    if screenSleeping || sessionInactive {
      entrance.endBridge()
      if opening && awaitingUnlock { park(); return }
      if (opening || mountingSpace) && !closing && !awaitingUnlock { endSession(); return }
      visibilityChange?.cancel()
      forgetInput()
      viewer?.setVisible(false)
    } else {
      updateVisibility()
    }
  }
  @objc private func spaceChanged(_ n: Notification) {
    if opening, !closing, keyPrompt == nil {
      if parked { return }
      if viewer?.phase == .live || awaitingUnlock { park() } else { endSession() }
      return
    }
    updateVisibility()
  }
  func applicationDidHide(_ n: Notification) { updateVisibility() }
  func applicationDidUnhide(_ n: Notification) { updateVisibility() }
  func applicationDidBecomeActive(_ n: Notification) {
    if window?.entering == true {stats?.write("activated")}
    updateVisibility()
    sourceDidChange()
  }
  private var onScreen: Bool {
    guard let window else { return false }
    return !screenSleeping && !sessionInactive && !NSApp.isHidden
      && window.isVisible && window.isOnActiveSpace
      && window.occlusionState.contains(.visible)
  }
  private func updateVisibility() {
    visibilityChange?.cancel()
    updatePointer()
    guard !closing, !opening, !transition, let viewer else { return }
    if onScreen {
      let returning = !viewer.visible
      viewer.setVisible(true)
      if returning { stats?.write("returnToSpace", viewer) }
      if surface.pendingReveal && surface.latestFrameID != nil { surface.settle() }
      return
    }
    if entrance.bridging {entrance.endBridge()}
    // Ignore temporary occlusion as AppKit moves a window between Spaces. A visible
    // remote desktop on a second display still streams even when it is not key.
    let deferred = DispatchWorkItem { [weak self, weak viewer] in
      guard let self, let viewer, self.viewer === viewer, !self.transition,
        !self.closing, !self.onScreen
      else { return }
      self.down.removeAll()
      self.buttons.removeAll()
      viewer.setVisible(false)
    }
    visibilityChange = deferred
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: deferred)
  }
  func windowDidFailToExitFullScreen(_ window: NSWindow) { finishSpace() }
  func windowDidResignKey(_ n: Notification) {
    if (n.object as? NSWindow) === window {viewer?.stopSound()}
    releaseInput()
  }
  func applicationDidResignActive(_ n: Notification) {
    releaseInput()
    updateVisibility()
  }
  @objc private func sourceDidChange() {
    guard !tracking, !closing, window?.isKeyWindow == true, NSApp.isActive,
      window?.attachedSheet == nil, onScreen, let viewer, viewer.hasFrame else { return }
    let name = KeyboardSource.selected
    if observedLayout != name { composer.reset(); observedLayout = name }
    viewer.followLayout(name)
  }
  private func releaseInput() {
    motionView.cancel(redraw:viewer?.phase == .live && onScreen)
    viewer?.release()
    forgetInput()
  }
  private func forgetInput() {
    optionSpace.stop()
    motionView.cancel()
    pointer.setLive(false)
    observedLayout = nil
    composer.reset()
    modifiers.removeAll()
    down.removeAll()
    buttons.removeAll()
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if window != nil && !opening && !cancelPending {openSession();return true}
    #if BR_DUPLEX
      if permitsSharing && CommandLine.arguments.contains("--sharing-settings") {
        host.show()
        return true
      }
    #endif
    item?.button?.performClick(nil)
    return true
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  private func stopViewer() {
    #if BR_DUPLEX
      choosingPeer=false
    #endif
    if mountingSpace {mountingSpace=false;transition=false}
    motionView.cancel()
    cancelFirstPictureTimer()
    change?.cancel()
    change = nil
    visibilityChange?.cancel()
    focusTicket += 1
    opening = false
    parked = false
    awaitingUnlock = false
    wakeIntent = false
    selectedAt = -Double.infinity
    selectedScreen = nil
    activationOwner = nil
    if let keyPrompt, NSApp.modalWindow === keyPrompt.window { NSApp.abortModal() }
    keyPrompt = nil
    entrance.cancel()
    discardFirstFrame()
    visibilityChange = nil
    releaseInput()
    viewer?.connectionStage = nil
    viewer?.changed = nil
    viewer?.decoded = nil
    viewer?.paired = nil
    viewer?.stop()
    viewer = nil
    attempt = nil
    savingPair = false
    paired = false
    waitingForPair = false
    surface?.blank()
    resumePending = false
    resumeControl?.isHidden = true
    resumeControl = nil
    notice.isHidden = true
    waves.cancel()
    notice.stringValue = ""
    refreshMenu()
  }
  @objc func endSession() {
    guard let window, !closing else { return }
    closing = true
    stopViewer()
    if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
    // A Space animation can outlive Disconnect. Stop traffic now and close at its boundary.
    if !transition { closeWindow(); return }
    // AppKit can omit the final delegate callback if the Space disappeared.
    // Traffic and ownership have already been revoked synchronously.
    let job = DispatchWorkItem { [weak self, weak window] in
      guard let self, let window, self.window === window, self.closing else { return }
      self.transition = false
      self.closeWindow()
    }
    closingTimer = job
    DispatchQueue.main.asyncAfter(deadline: .now()+2.5, execute: job)
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    endSession()
    return false
  }
  private func closeWindow() {
    guard let window else { return }
    closingTimer?.cancel()
    closingTimer = nil
    window.delegate = nil
    window.forward = nil
    surface.presented = nil
    surface.resize = nil
    window.close()
    self.window = nil
    surface = nil
    retries = 0
    closing = false
    refreshMenu()
    // A menu-bar app can stay active after its only Space goes away. Yield
    // only our own activation, and only if no newer action has taken over.
    let ticket = focusTicket
    DispatchQueue.main.async { [weak self] in
      guard let self, self.focusTicket == ticket, self.window == nil, self.viewer == nil,
        !self.closing, !self.opening, !self.tracking, !self.entrance.active,
        self.keyPrompt == nil, NSApp.isActive, NSApp.modalWindow == nil,
        NSApp.keyWindow == nil, NSApp.mainWindow == nil else { return }
      NSApp.deactivate()
    }
  }
  #if BR_DUPLEX
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
      host.applicationShouldTerminate(sender)
    }
  #endif
  func applicationWillTerminate(_ n: Notification) {
    stopViewer()
    entrance.stop()
    #if BR_DUPLEX
      host.applicationWillTerminate(n)
    #endif
  }
  func forward(_ event: NSEvent) -> Bool {
    guard !tracking, !closing, !opening, !transition, !entrance.active, let viewer, let window,
      window.isKeyWindow, onScreen,
      window.attachedSheet == nil, NSApp.isActive,
      event.timestamp > 0, now() - event.timestamp < 0.35
    else { return false }
    // Let this button track the press natively. No click or coordinates
    // are sent to the remote application, even if ownership changes.
    if viewer.phase == .locked { return false }
    if viewer.phase == .local, event.type == .leftMouseDown, let resumeControl,
       !resumeControl.isHidden, resumeControl.window === window,
       resumeControl.bounds.contains(resumeControl.convert(event.locationInWindow, from: nil)) {
      return false
    }
    let motion: Bool
    var motionTime = event.timestamp
    switch event.type {
    case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      motion = true
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      motion = false  // Flush the drag with this event's exact coordinates.
    case .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .magnify:
      motion = false
      pointer.barrier()
    default: return false
    }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    var s = Stroke(action: .move, flags: UInt64(flags.rawValue))
    switch event.type {
    case .keyDown, .keyUp, .flagsChanged:
      let k = event.keyCode
      // Keep system navigation, force-quit, lock, Fn and layout shortcuts local.
      // A printable key still carries the Caps Lock flag, without toggling Black.
      if k == 63 || k == 57 || (k == 49 && flags.contains(.control))
        || (flags.contains(.command)
          && (k == 48 || ([3,12].contains(k) && flags.contains(.control))
            || ([12,53].contains(k) && flags.contains(.option))))
      {
        return false
      }
      if event.type == .keyDown || event.type == .flagsChanged { sourceDidChange() }
      s.key = k
      if event.type == .flagsChanged {
        guard modifierMask(k) != 0 else { return false }
        s.action = .flags
        // Device-independent flags are shared by left and right variants.
        let flag = modifierMask(k)
        let opposite = modifiers.contains { $0 != k && modifierMask($0) == flag }
        let pressed = (s.flags & flag) != 0 && !(opposite && modifiers.contains(k))
        if pressed { modifiers.insert(k) } else { modifiers.remove(k) }
        s.modifierDown = pressed
      } else if event.type == .keyDown {
        if event.isARepeat && !down.contains(k) { return true }
        s.action = .keyDown
        if event.isARepeat { s.repeated = true }
        let remoteShortcut=k==49 && flags.intersection([.option,.command,.control,.shift,.function]) == .option
        if viewer.hasFrame && !remoteShortcut {
          switch composer.process(k, flags:flags, repeatKey:event.isARepeat, source:KeyboardSource.current()) {
          case .consume: return true
          case .text(let value): s.text = value
          case .pass: break
          }
        }
        if !remoteShortcut && s.text == nil && flags.intersection([.command, .control, .function]).isEmpty,
          let chars = event.characters, !chars.isEmpty, chars.utf16.count <= 16,
          chars.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) && !(0xf700...0xf8ff).contains($0.value)
          })
        {
          s.text = chars
        }
      } else {
        if composer.keyUp(k) {return true}
        guard down.remove(k) != nil else { return true }
        s.action = .keyUp
      }
    case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp,
      .otherMouseUp,
      .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved, .scrollWheel, .magnify:
      var location = event.locationInWindow
      if motion {
        guard viewer.phase == .live, viewer.hasFrame, viewer.visible else { return true }
        pointer.setLive(true)
        guard let sample = pointer.location(event, in: window, hovering: buttons.isEmpty) else { return true }
        (location, motionTime) = sample
      }
      let p = surface.convert(location, from: nil)
      let r = surface.imageRect.isEmpty ? surface.bounds : surface.imageRect
      guard r.width > 0, r.height > 0 else { return false }
      if buttons.isEmpty && !window.styleMask.contains(.fullScreen) &&
          p.y > surface.bounds.maxY - 30 { return false }
      let inside = p.x >= r.minX && p.x <= r.maxX && p.y >= r.minY && p.y <= r.maxY
      if !inside && buttons.isEmpty { return false }
      if let point = surface.normalized(p) {
        s.x = point.x
        s.y = point.y
      }
      if event.type == .magnify {
        guard viewer.phase == .live, viewer.hasFrame, viewer.visible,
              !surface.imageRect.isEmpty else { return true }
        s.action = .scroll
        s.trackPhase = UInt8(exactly: event.phase.rawValue)
        s.trackMomentum = 0
        s.pinch = Double(event.magnification)
        guard s.valid else { return true }
      } else if event.type == .scrollWheel {
        if !event.momentumPhase.isEmpty && !viewer.hasFrame { return true }
        let units = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
        s.action = .scroll
        s.dx = event.scrollingDeltaX * units
        s.dy = event.scrollingDeltaY * units
        if event.hasPreciseScrollingDeltas {
          s.trackPhase = UInt8(exactly: event.phase.rawValue)
          s.trackMomentum = UInt8(exactly: event.momentumPhase.rawValue)
          // A zero-delta end terminates panning before inertia or a pinch.
          if s.dx == 0 && s.dy == 0 &&
             (viewer.phase != .live || (event.phase.isEmpty && event.momentumPhase.isEmpty)) { return true }
        } else if abs(s.dx) + abs(s.dy) < 0.5 { return true }
        guard s.valid else { return true }
      } else if event.type != .mouseMoved {
        s.button = event.buttonNumber
        guard s.button < 3 else { return false }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
          s.action = .down
          s.clicks = min(10, event.clickCount)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
          guard buttons.remove(s.button) != nil else { return true }
          s.action = .up
          s.clicks = min(10, event.clickCount)
        default:
          guard buttons.contains(s.button) else { return true }
          s.action = .drag
        }
      }
    default: return false
    }
    if motion {
      pointer.offer(s, time: motionTime, to: viewer)
      if s.action == .drag { motionView.moved(s,epoch:viewer.epoch) }
      return true
    }
    if s.action == .up { pointer.finish(s, time: event.timestamp, to: viewer) }
    if let eventID=viewer.input(s) {
      switch s.action {
      case .down: motionView.press(s,id:eventID,epoch:viewer.epoch)
      case .up: motionView.moved(s,epoch:viewer.epoch,releaseID:eventID)
      default: motionView.cancel(redraw:true)
      }
      if s.action == .keyDown { down.insert(s.key) }
      if s.action == .down { buttons.insert(s.button) }
    }
    return true
  }
}
@main enum ClientMain {
  static func main() {
    let app = NSApplication.shared
    let delegate = ClientApp()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
