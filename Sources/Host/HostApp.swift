import AppKit
import ApplicationServices

final class HostApp: NSObject, NSApplicationDelegate {
  private let waves = Waves()
  private var remoteVisible = false
  private var expectedMode:(epoch:UInt64,id:CGDirectDisplayID,mode:Int32)?
  let server = Server(), displays = DisplayWorker(ScopedDisplays()), capture = Capture(),
    priority = LocalPriority(),
    safety = SessionSafety()
  lazy var input = RemoteInput(priority.marker)
  private let windowProbe = WindowProbe()
  private let keyboard = SessionKeyboard()
  let state = NSTextField(labelWithString: "Screen sharing is off")
  let button = NSButton(title: "Allow \(Route.peerName) to Connect", target: nil, action: nil)
  let secret = NSTextField(labelWithString: "")
  let revoke = NSButton(title: "Forget \(Route.peerName)", target: nil, action: nil)
  var window: NSWindow!, item: NSStatusItem!, active = false
  var pairing: Data?
  private var invitation = Invitation.requested
  private var sealed = false
  private var menu = NSMenu()
  private var mayHost: () -> Bool = {true}
  private var sharingChanged: (() -> Void)?
  private let sharingDivider = NSMenuItem.separator()
  var canView: Bool {
    !authorizing && pairing == nil && !server.inboundBusy && !displays.pending
  }
  #if BR_DUPLEX
    func install(in menu:NSMenu, item:NSStatusItem, mayHost:@escaping ()->Bool,
                 changed:@escaping ()->Void) {
      self.menu=menu
      self.item=item
      self.mayHost=mayHost
      server.permitsIncoming = { [weak self] in
        guard let self else {return false}
        return self.active && self.mayHost()
      }
      setup()
      self.sharingChanged=changed
      startup.begin(arguments: CommandLine.arguments, invitation: invitation != nil)
      if startup.pending {
        DispatchQueue.main.async { [weak self] in self?.restoreSharing() }
      }
    }

    func refreshSharingMenu() {
      let busy = !mayHost()
      if !busy && startup.waitingForRole {
        DispatchQueue.main.async { [weak self] in self?.restoreSharing() }
      }
      let connected = active && server.hasPeer
      let showSharing = !busy || active || authorizing
      // The client's first command is hidden while receiving or authorizing.
      sharingDivider.isHidden = !showSharing || (!busy && !canView)
      access.isHidden = !showSharing
      status.isHidden = !connected && !authorizing && !(active && !canView)
      disconnectItem.isHidden = !connected
      panel.isHidden = busy || connected || (secret.isHidden && revoke.isHidden)
      if !canView {item.button?.toolTip = state.stringValue}
    }
  #endif
  private let disconnectItem = NSMenuItem(
    title: "Disconnect \(Route.peerName)", action: #selector(disconnectWhite), keyEquivalent: "")
  private var authorizing = false
  private var accessRequest: UInt64 = 0
  private var startup = SharingStartup()
  private var startupDelay: DispatchWorkItem?
  private let credentials = DispatchQueue(label: "BlackRemote.host.pair", qos: .userInitiated)
  private let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
  private let access = NSMenuItem(title: "", action: #selector(toggle), keyEquivalent: "")
  private let panel = NSMenuItem(
    title: "Open Black Remote Host", action: #selector(show), keyEquivalent: "")

  func applicationDidFinishLaunching(_ notification: Notification) {setup()}
  private func setup() {
    buildUI()
    NotificationCenter.default.addObserver(self,selector:#selector(refreshPermissions),
      name:NSApplication.didBecomeActiveNotification,object:nil)
    let movement=RemoteMotionStatistics()
    let timing=CommandLine.arguments.contains("--stream-statistics") ? SourceTimingStatistics():nil
    if CommandLine.arguments.contains("--stream-statistics") {
      let statistics = StreamStatistics()
      server.statistics = statistics.record
      if let timing {server.observe=timing.record}
      capture.entryMark = { [weak self] index,epoch in self?.server.noteEntry(index,epoch:epoch) }
      input.beforePost = {kind,event in
        timing?.beforePost(kind,event)
        if kind == .leftMouseDown || kind == .leftMouseUp || kind == .leftMouseDragged {
          movement?.observe(kind,event,tap:false)
        }
      }
      if let movement {
        windowProbe.measured = { movement.landing($0,$1,$2) }
        server.gripDuration = { seconds,ok in
          movement.landing(25,seconds*1e6,ok ? 1:0)
        }
      }
    }
    priority.remoteEvent = { [weak self] kind,event in
      timing?.echo(kind,event)
      if kind == .mouseMoved || kind == .scrollWheel { return }
      movement?.observe(kind,event,tap:true)
      if kind == .leftMouseDragged { self?.windowProbe.firstDragEcho(at:event.location) }
      if kind == .leftMouseUp { self?.windowProbe.released(at:event.location) }
    }
    windowProbe.mayFinish = { [weak self] epoch,up in
      self?.server.mayFinishDrag(epoch,up) == true
    }
    server.holdingWindow = { [weak self] epoch,press in
      guard let self, self.input.primaryOnly else { return false }
      return self.windowProbe.holding(epoch:epoch,press:press)
    }
    windowProbe.landing = { [weak self] value,epoch,press,stamp in
      self?.server.windowLanding(value,epoch:epoch,press:press,observed:stamp)
    }
    server.reconnectListener = { [weak self] in self?.active == true }
    server.sourceRaster = { [weak self] desktop,planning in
      // Prepare the predicted encoder while Quartz switches modes. Recheck
      // the actual backing grid before starting capture, including a resume.
      let id = CGMainDisplayID()
      guard let mode = planning ? Layout.best(id,desktop) : CGDisplayCopyDisplayMode(id),
            mode.pixelWidth == mode.width * 2, mode.pixelHeight == mode.height * 2 else {return nil}
      if planning,let self,CGDisplayIsBuiltin(id) != 0 {
        self.expectedMode=(self.server.epoch,id,mode.ioDisplayModeID)
      }
      return Desktop(w:mode.pixelWidth,h:mode.pixelHeight,scale:2)
    }
    server.waitingForNetwork = { [weak self] in
      guard let self, self.active else { return }
      self.update("Waiting for Tailscale")
    }
    displays.observeExit { [weak self] in self?.verifyDesktop() }
    NotificationCenter.default.addObserver(
      self, selector: #selector(verifyDesktop),
      name: NSApplication.didChangeScreenParametersNotification, object: nil)
    server.readyToControl = { [weak self] in
      guard let self else { return false }
      return self.priority.healthy && self.safety.usable && CGPreflightPostEventAccess()
        && CGPreflightScreenCaptureAccess()
    }
    server.reviewConsole = { [weak self] finish in
      guard let self else {finish(false,now());return}
      self.safety.review { [weak self] valid,stamp in
        guard let self else {finish(false,stamp);return}
        finish(valid && self.priority.healthy && CGPreflightPostEventAccess()
               && CGPreflightScreenCaptureAccess(),stamp)
      }
    }
    server.post = { [weak self] s in
      if s.action == .release {
        timing?.clearMotion()
        self?.windowProbe.cancel()
      }
      guard let self, !self.priority.launcher.consume(s, command: self.input.sendEditorCommand) else { return }
      self.input.accept(s)
    }
    server.trackWindow = { [weak self] s,epoch,id in self?.windowProbe.observe(s,epoch:epoch,id:id) }
    windowProbe.candidate = { [weak self] box,epoch,id in
      guard let self,self.input.primaryOnly else {return false}
      return self.server.prepareDrag(box,epoch:epoch,press:id)
    }
    windowProbe.confirmed = { [weak self] box,epoch,id in
      self?.server.confirmDrag(box,epoch:epoch,press:id)
    }
    windowProbe.invalidated = { [weak self] epoch,id in
      self?.server.stopProjection(epoch:epoch,press:id)
    }
    server.layout = { [weak self] name in self?.keyboard.follow(name) }
    priority.readingVoice = { [weak self] in self?.server.readingVoice == true }
    priority.hasControl = { [weak self] in
      guard let self, self.active else { return false }
      return self.server.phase == .live
    }
    priority.activity = { [weak self] origin in
      guard let self, self.active else { return }
      self.server.physical(origin: origin)
    }
    priority.interrupted = { [weak self] in
      SoundTrace.note(46, 1)
      self?.stop("Input monitoring stopped")
    }
    server.restoring = { [weak self] in self?.displays.pending ?? true }
    server.begin = { [weak self] d, e in
      guard let self else { return }
      self.capture.prepareCatalog()
      self.displays.activate(d) { [weak self] ok in
        guard let self, self.server.epoch == e, self.server.phase == .live else { return }
        self.expectedMode=nil
        guard ok else {
          self.server.reject("Couldn’t mirror the displays")
          return
        }
        self.server.noteEntry(2,epoch:e)
        self.showEntryLight()
        self.input.updateBounds()
        self.server.fitSource(CGDisplayBounds(CGMainDisplayID()).size)
        self.capture.start(self.server.captureTarget ?? d, epoch: e)
      }
      // AppKit may coalesce display notifications. Check just the mode,
      // never a window or a pixel, if the transition is still in flight.
      if self.expectedMode?.epoch==e {
        for delay in [0.36,0.425,0.480] {
          DispatchQueue.main.asyncAfter(deadline:.now()+delay) { [weak self] in
            self?.prepareDisplayIfReady(e)
          }
        }
      }
    }
    server.suspend = { [weak self] in
      self?.keyboard.restore()
      self?.capture.stop()
      self?.input.dropBounds()
    }
    server.resume = { [weak self] d, e in
      self?.displays.retained { [weak self] held in
        guard let self, self.server.epoch == e, self.server.phase == .live else { return }
        guard held else {
          self.server.reject("Desktop unavailable")
          return
        }
        self.server.noteEntry(2,epoch:e)
        self.remoteVisible = true
        self.input.updateBounds()
        self.server.fitSource(CGDisplayBounds(CGMainDisplayID()).size)
        self.capture.start(self.server.captureTarget ?? d, epoch: e)
      }
    }
    server.end = { [weak self] in
      guard let self else { return }
      self.keyboard.restore()
      self.capture.stop()
      self.input.dropBounds()
      let returning = self.server.phase == .local && self.remoteVisible
      self.displays.restore { [weak self] ok in
        // The viewer command becomes available when the last display
        // transaction is finished, even if no menu is open during teardown.
        self?.sharingChanged?()
        // The scoped display helper has already relinquished its own
        // Quartz transaction. A foreign display must never end the host.
        guard ok, let self, returning, self.active, self.server.phase == .local,
          !self.displays.pending, self.safety.usable
        else { return }
        // Re-query screens after Quartz restores the physical desktop, never inside the tap.
        self.waves.play(on: nil, anchor: 0.78, returning: true)
      }
    }
    server.status = { [weak self] p in
      guard let self, self.active else { return }
      if p != .live {
        self.expectedMode=nil
        if p != .background { self.remoteVisible = false }
        self.waves.cancel()
      }
      switch p {
      case .local: self.update("Paused on \(Route.localName)")
      case .locked: self.update("\(Route.localName) is locked")
      case .live: self.update("\(Route.peerName) is in control")
      case .background: self.update("Video paused on \(Route.peerName)")
      default: self.update("Waiting for \(Route.peerName)")
      }
    }
    server.paired = { [weak self] in
      guard let self else { return }
      if let pairing = self.pairing {
        if !Pair.save(pairing, replace: false) {
          self.stop("Couldn’t save the pairing key")
          return
        }
        self.pairing = nil
        self.secret.stringValue = ""
        self.secret.isHidden = true
        self.revoke.isHidden = false
      }
      self.window.orderOut(nil)
    }
    server.listening = { [weak self] in
      guard let self, self.active else { return }
      self.update(
        self.pairing == nil || self.sealed ? "Waiting for \(Route.peerName)" : "Enter this code on \(Route.peerName)")
    }
    server.failure = { [weak self] message in self?.stop(message) }
    capture.protectedWindows = { [weak self] in
      guard let self else { return [] }
      var ids = self.waves.pinForCapture()
      if self.window.isVisible, self.window.windowNumber > 0 {
        ids.insert(CGWindowID(self.window.windowNumber))
      }
      return ids
    }
    capture.missingExclusion = { [weak self] in
      self?.waves.cancel()
      self?.window.orderOut(nil)
    }
    capture.soundFeed = { [weak self] e in self?.server.soundFeed(for:e) }
    capture.frame = { [weak self] b, e in
      guard let self else {return}
      self.server.frame(b,epoch:e,generated:self.capture.displayTime,damage:self.capture.damage)
    }
    capture.failure = { [weak self] reason in self?.server.reject(reason) }
    safety.observe { [weak self] locked in
      guard let self else { return }
      if self.active { self.server.lock(locked) }
      if !locked { self.restoreSharing() }
    }
    _ = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
    ) { [weak self] _ in
      if self?.server.phase == .live || self?.server.phase == .background {
        self?.server.physical()
      }
    }
    if CommandLine.arguments.contains("--preflight") {
      let tapOK =
        CommandLine.arguments.contains("--check-tap") && CGPreflightListenEventAccess()
        && priority.install()
      priority.stop()
      let report =
        "Tap=\(tapOK) ScreenCapture=\(CGPreflightScreenCaptureAccess()) PostEvent=\(CGPreflightPostEventAccess()) ListenEvent=\(CGPreflightListenEventAccess()) Console=\(safety.usable)\n"
      print(report)
      if CommandLine.arguments.contains("--check-window-control") {
        print("WindowControl=\(AXIsProcessTrusted())")
      }
      fflush(stdout)
      if CommandLine.arguments.contains("--report") {
        let dest = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
          .appendingPathComponent("host-preflight.txt")
        try? report.write(to: dest, atomically: true, encoding: .utf8)
      }
      NSApp.terminate(nil)
    }
  }
  private func showEntryLight() {
    guard !remoteVisible else {return}
    remoteVisible=true
    let main=NSScreen.screens.first(where:{Waves.number($0)==CGMainDisplayID()})
    waves.play(on:main ?? NSScreen.screens.first,anchor:0.78)
  }
  private func prepareDisplayIfReady(_ e:UInt64) {
    guard let target=expectedMode,target.epoch==e,active,displays.pending,
          server.epoch==e,server.phase == .live,server.holdsDesktop,
          server.hasPeer,CGMainDisplayID()==target.id else {return}
    let layout=Layout.read()
    guard let main=layout.first(where:{$0.main}),main.master==0,
          layout.allSatisfy({$0.id==main.id || $0.master==main.id}),
          main.id==target.id,main.mode==target.mode,server.readyToControl() else {return}
    expectedMode=nil
    showEntryLight()
    capture.prepareDisplay(layout,epoch:e)
  }
  @objc private func verifyDesktop() {
    if displays.pending {prepareDisplayIfReady(server.epoch);return}
    guard active, server.holdsDesktop, !displays.pending else { return }
    let generation = server.epoch
    displays.inspect { [weak self] matches in
      guard let self, self.active, self.server.epoch == generation,
            self.server.holdsDesktop, !self.displays.pending else { return }
      if !matches { self.server.physical() }
      else { self.input.updateBounds() }
    }
  }
  private func buildUI() {
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 474, height: 200),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = "Black Remote"
    window.center()
    window.isReleasedWhenClosed = false
    state.font = .systemFont(ofSize: 19, weight: .semibold)
    state.alignment = .center
    state.maximumNumberOfLines = 2
    state.lineBreakMode = .byWordWrapping
    state.preferredMaxLayoutWidth = 436
    secret.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
    secret.isSelectable = true
    secret.isHidden = true
    button.bezelStyle = .rounded
    button.controlSize = .large
    button.target = self
    button.action = #selector(toggle)
    revoke.bezelStyle = .rounded
    revoke.target = self
    revoke.action = #selector(forget)
    revoke.isHidden = true
    let actions = NSStackView(views: [revoke, button])
    actions.spacing = 12
    let stack = NSStackView(views: [state, secret, actions])
    stack.orientation = .vertical
    stack.spacing = 20
    stack.translatesAutoresizingMaskIntoConstraints = false
    let root = window.contentView!
    root.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
      stack.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -24),
    ])
    #if BR_DUPLEX
    menu.addItem(sharingDivider)
    #else
    let main = NSMenu()
    let appItem = NSMenuItem()
    let editItem = NSMenuItem()
    main.addItem(appItem)
    main.addItem(editItem)
    let application = NSMenu()
    let edit = NSMenu(title: "Edit")
    appItem.submenu = application
    editItem.submenu = edit
    application.addItem(
      withTitle: "Quit Black Remote Host", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    edit.addItem(
      withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
    NSApp.mainMenu = main
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    StatusGlyph.install(on: item, host: true)
    #endif
    menu.autoenablesItems = false
    status.isEnabled = false
    menu.addItem(status)
    #if !BR_DUPLEX
    menu.addItem(.separator())
    #endif
    access.target = self
    panel.target = self
    disconnectItem.target = self
    menu.addItem(disconnectItem)
    menu.addItem(access)
    menu.addItem(panel)
    #if !BR_DUPLEX
    menu.addItem(.separator())
    menu.addItem(
      withTitle: "Quit Black Remote Host", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    ).target = NSApp
    item.menu = menu
    #endif
    update("Screen sharing is off")
    if !CommandLine.arguments.contains("--preflight") &&
       (invitation != nil || CommandLine.arguments.contains("--sharing-settings")) {show()}
  }
  @objc private func disconnectWhite() {
    guard active, server.hasPeer else { return }
    server.disconnectWhite()
  }
  @objc func show() {
    // Never expose pairing or revocation controls to a connected viewer.
    guard mayHost(), !server.hasPeer else { item.button?.performClick(nil); return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }
  func update(_ message: String) {
    state.stringValue = message
    status.title = message
    #if !BR_DUPLEX
    item.button?.toolTip = "Black Remote Host — " + message
    disconnectItem.isHidden = !active || !server.hasPeer
    panel.isHidden = server.hasPeer
    #endif
    button.title = authorizing ? "Cancel" :
      (active ? "Stop Sharing" : (invitation == nil ? "Allow \(Route.peerName) to Connect" : "Pair with \(Route.peerName)"))
    if pendingPane != nil,!authorizing,!active {button.title="Open System Settings…"}
    access.title = pendingPane == nil ? button.title : "Open Privacy Settings…"
    panel.title = secret.isHidden ? "Sharing Settings…" : "Show Pairing Code"
    sharingChanged?()
  }
  private func explain(_ message: String) {
    update(message)
    show()
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  @objc func forget() {
    stop("\(Route.peerName) unpaired")
    guard Pair.forget() else {explain("Couldn’t remove the pairing key");return}
    revoke.isHidden = true
  }
  private enum AccessPane: String {
    case recording="Privacy_ScreenCapture"
    case control="Privacy_Accessibility"
    case monitoring="Privacy_ListenEvent"
    var name:String {
      switch self {
      case .recording:return "Screen Recording"
      case .control:return ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion:27,minorVersion:3,patchVersion:0))
          ? "System & App Protection Override":"Accessibility"
      case .monitoring:return "Input Monitoring"
      }
    }
    static var missing:AccessPane? {
      if !CGPreflightScreenCaptureAccess() {return .recording}
      if !CGPreflightPostEventAccess() {return .control}
      if !CGPreflightListenEventAccess() {return .monitoring}
      return nil
    }
    func request() {
      switch self {
      case .recording:_=CGRequestScreenCaptureAccess()
      case .control:_=CGRequestPostEventAccess()
      case .monitoring:_=CGRequestListenEventAccess()
      }
    }
    func open() {
      for identifier in ["com.apple.settings.PrivacySecurity.extension","com.apple.preference.security"] {
        if let url=URL(string:"x-apple.systempreferences:\(identifier)?\(rawValue)"),
           NSWorkspace.shared.open(url) {return}
      }
      if let url=URL(string:"x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") {
        NSWorkspace.shared.open(url)
      }
    }
  }
  private var pendingPane:AccessPane?
  @objc func refreshPermissions() {
    if startup.pending { restoreSharing() }
    guard let prior=pendingPane,!authorizing,!active else{return}
    let missing=AccessPane.missing
    guard missing != prior else{return}
    pendingPane=missing
    update(missing.map{"Allow \($0.name)"} ?? "Screen sharing is off")
  }
  private func requestAccess(_ pane:AccessPane) {
    pendingPane=pane
    // Register this signed process in the system pane, including on first
    // use. A previous denial need not produce a new system alert.
    explain("Allow \(pane.name)")
    pane.request()
    DispatchQueue.main.async { [weak self] in
      guard let self,!self.active,!self.authorizing,self.pendingPane==pane,self.mayHost() else{return}
      self.refreshPermissions()
      if self.pendingPane==pane {pane.open()}
    }
  }
  private func cancelStartup() {
    startup.cancel()
    startupDelay?.cancel()
    startupDelay = nil
  }
  private func retryStartup() {
    guard let delay = startup.nextDelay() else { return }
    startupDelay?.cancel()
    let job = DispatchWorkItem { [weak self] in self?.restoreSharing() }
    startupDelay = job
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job)
  }
  private func restoreSharing() {
    guard startup.pending, !active, !authorizing, pairing == nil, invitation == nil else { return }
    startupDelay?.cancel()
    startupDelay = nil
    guard startup.available(mayHost()) else { return }
    guard safety.usable, AccessPane.missing == nil else { retryStartup(); return }
    authorize(automatic: true)
  }
  @objc func toggle() {
    cancelStartup()
    if active || authorizing {
      stop("Screen sharing is off")
      return
    }
    guard mayHost() else { return }
    guard safety.usable else {
      explain("Unlock \(Route.localName)")
      return
    }
    if let pane=AccessPane.missing {
      requestAccess(pane)
      return
    }
    pendingPane=nil
    if CommandLine.arguments.contains("--permissions-only") {
      explain("Ready to pair")
      return
    }
    authorize(automatic: false)
  }
  private func authorize(automatic: Bool) {
    // Keep Quit and Cancel responsive during an OS keychain confirmation.
    // No tap, listener or display transaction until the request succeeds.
    authorizing = true
    accessRequest &+= 1
    let request = accessRequest
      update("Waiting for Keychain")
    credentials.async { [weak self] in
      let result = Result { try Pair.current() }
      DispatchQueue.main.async {
        guard let self, self.authorizing, self.accessRequest == request else { return }
        self.authorizing = false
        switch result {
        case .failure:
          if automatic { self.update("Screen sharing is off"); self.retryStartup() }
          else { self.explain("Couldn’t read the pairing key") }
        case .success(let stored):
          if automatic && stored?.count != 32 {
            // Never display or generate a pairing code during login.
            self.cancelStartup()
            self.update("Screen sharing is off")
            return
          }
          self.startSharing(stored, automatic: automatic)
        }
      }
    }
  }
  private func startSharing(_ stored: Data?, automatic: Bool) {
    if automatic {
      guard startup.pending, startup.available(mayHost()), safety.usable,
            AccessPane.missing == nil, stored?.count == 32 else {
        update("Screen sharing is off")
        retryStartup()
        return
      }
    }
    guard mayHost() else {stop("Screen sharing is off");return}
    guard safety.usable else { explain("Unlock \(Route.localName)"); return }
    guard CGPreflightScreenCaptureAccess(), CGPreflightPostEventAccess(),
          CGPreflightListenEventAccess(), priority.install() else {
      priority.stop()
      if automatic { update("Screen sharing is off"); retryStartup(); return }
      requestAccess(AccessPane.missing ?? .monitoring)
      return
    }
    let key = stored ?? Pair.random()
    if stored == nil {
      pairing = key
      if let invitation {
        do { try invitation.seal(key) } catch {
          stop("Couldn’t create the invitation")
          show()
          return
        }
        sealed = true
        self.invitation = nil
        window.orderOut(nil)
      } else {
        secret.stringValue = key.base64EncodedString()
        secret.isHidden = false
        show()
      }
    } else {
      invitation = nil
      window.orderOut(nil)
        revoke.isHidden = false
    }
    displays.approveCurrentDisplays()
    active = true
    server.lock(false)
    update("Connecting…")
    do {
      try server.start(.incoming, key)
      cancelStartup()
      if stored != nil { SharingStartup.configureLoginIfNeeded() }
    } catch { stop("Tailscale unavailable") }
  }
  func stop(_ message: String) {
    cancelStartup()
    accessRequest &+= 1
    pendingPane=nil
    authorizing = false
    active = false
    remoteVisible = false
    waves.cancel()
    sealed = false
    priority.stop()
    server.stop()
    capture.stop()
    pairing = nil
    secret.stringValue = ""
    secret.isHidden = true
    update(message)
    if message != "Screen sharing is off" { show() }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    show()
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard server.hasPeer else { return .terminateNow }
    // Give the final authenticated stop a chance to reach White. Revoke
    // control and start restoring the desktop synchronously, before waiting.
    stop("Screen sharing is off")
    let finish = Timer(timeInterval: 0.32, repeats: false) { _ in
      sender.reply(toApplicationShouldTerminate: true)
    }
    RunLoop.main.add(finish, forMode: .common)
    RunLoop.main.add(finish, forMode: .modalPanel)
    return .terminateLater
  }
  func applicationWillTerminate(_ n: Notification) {
    stop("Screen sharing is off")
    displays.finish()
  }
}
#if !BR_DUPLEX
@main
#endif
enum HostMain {
  static func main() {
    let app = NSApplication.shared
    let delegate = HostApp()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
