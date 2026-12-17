import CoreAudio
import Foundation
import Darwin
import OSLog

private enum VoiceHAL {
  static let system = AudioObjectID(kAudioObjectSystemObject)
  static let pluginID = "org.blackremote.community.voice"
  static let deviceUID = pluginID + ".input"
  static let command: UInt32 = 0x62725669 // brVi
  static let version: UInt32 = 0x42525631
  static let millisecond: UInt64 = {
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    return 1_000_000 * UInt64(base.denom) / UInt64(base.numer)
  }()
  static func address(_ key: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal)
    -> AudioObjectPropertyAddress {
    .init(mSelector: key, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }
  static func number(_ id: UInt32, _ key: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal)
    -> UInt32? {
    var a = address(key, scope), value: UInt32 = 0, n: UInt32 = 4
    guard id != 0, AudioObjectGetPropertyData(id, &a, 0, nil, &n, &value) == noErr, n == 4
    else { return nil }
    return value
  }
  static func lookup(_ key: UInt32, _ uid: String) -> UInt32? {
    var a = address(key), id: UInt32 = 0, n: UInt32 = 4
    let string = uid as CFString
    var ref = Unmanaged.passUnretained(string)
    let status = withExtendedLifetime(string) {
      AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout.size(ofValue: ref)), &ref, &n, &id)
    }
    return status == noErr && n == 4 && id != 0 ? id : nil
  }
  static func uid(_ id: UInt32) -> String? {
    var a = address(kAudioDevicePropertyDeviceUID), value: Unmanaged<CFString>?
    var n = UInt32(MemoryLayout.size(ofValue: value))
    guard id != 0, AudioObjectGetPropertyData(id, &a, 0, nil, &n, &value) == noErr else { return nil }
    return value?.takeRetainedValue() as String?
  }
  static var current: UInt32? { number(system, kAudioHardwarePropertyDefaultInputDevice) }
  static var microphone: UInt32? {
    guard let id = lookup(kAudioHardwarePropertyTranslateUIDToDevice, deviceUID),
          uid(id) == deviceUID, number(id, kAudioDevicePropertyDeviceIsAlive) == 1,
          number(id, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeInput) == 1
    else { return nil }
    return id
  }
  static func select(_ id: UInt32) -> Bool {
    var a = address(kAudioHardwarePropertyDefaultInputDevice), value = id
    guard AudioObjectSetPropertyData(system, &a, 0, nil, 4, &value) == noErr else { return false }
    for _ in 0..<30 {
      if current == id { return true }
      usleep(5_000)
    }
    return current == id
  }
  // Never override a route the user has chosen during a session.
  static func restore(_ previous: String) {
    guard previous != deviceUID, let previousID = lookup(kAudioHardwarePropertyTranslateUIDToDevice, previous),
          uid(previousID) == previous, let active = current, uid(active) == deviceUID
    else { return }
    _ = select(previousID)
  }
}

// Core Audio checks the helper's signature from a different account. Stage
// only the signed, credential-free helper, without opening the app or home
// directory to other users. The helper and its parent can both clean up.
private enum VoiceExecutable {
  static let prefix = "/private/tmp/BRVoice."
  static let name = "BlackRemoteVoice"
  static func stage() -> URL? {
    let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/" + name)
    var template = Array((prefix + "XXXXXXXXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { return nil }
    let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    let executable = root.appendingPathComponent(name)
    guard copyfile(source.path, executable.path, nil,
                   copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0,
          chmod(executable.path, 0o744) == 0, chmod(root.path, 0o711) == 0,
          FileManager.default.contentsEqual(atPath: executable.path, andPath: source.path)
    else { remove(executable); return nil }
    return executable
  }
  static func valid(_ file: URL) -> Bool {
    let dir = file.deletingLastPathComponent()
    let part = dir.lastPathComponent
    let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    var st = stat()
    return file.lastPathComponent == name && part.hasPrefix("BRVoice.") &&
      part.utf8.count == "BRVoice.".utf8.count + 12 &&
      dir.deletingLastPathComponent().resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path &&
      lstat(dir.path, &st) == 0 && st.st_uid == geteuid() && st.st_mode & S_IFMT == S_IFDIR &&
      st.st_mode & 0o022 == 0 && lstat(file.path, &st) == 0 && st.st_uid == geteuid() &&
      st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1 && st.st_mode & 0o022 == 0
  }
  static func remove(_ file: URL) {
    guard valid(file) else { return }
    _ = Darwin.unlink(file.path)
    _ = Darwin.rmdir(file.deletingLastPathComponent().path)
  }
}

#if BR_VOICE_HELPER || BR_VOICE_CHECK
private final class VoiceLease {
  enum Action: UInt32 { case open = 1, renew, close, samples }
  let plugin: UInt32
  private var token = UUID().uuid
  private var sequence: UInt64 = 0
  private var lastPulse: UInt64 = 0
  private(set) var active = false
  private(set) var failure: OSStatus = 0

  init?() {
    guard let id = VoiceHAL.lookup(kAudioHardwarePropertyTranslateBundleIDToPlugIn, VoiceHAL.pluginID)
    else { return nil }
    var a = VoiceHAL.address(VoiceHAL.command)
    guard AudioObjectHasProperty(id, &a) else { return nil }
    plugin = id
  }

  @discardableResult private func send(_ action: Action, _ generation: UInt32 = 0, _ samples: Data = Data())
    -> Bool {
    guard samples.count <= 3_840, samples.count % 4 == 0 else { return false }
    let now = mach_continuous_time()
    sequence &+= 1
    var packet = Data(capacity: 48 + samples.count)
    func append<T>(_ n: T) { withUnsafeBytes(of: n) { packet.append(contentsOf: $0) } }
    append(VoiceHAL.version)
    append(action.rawValue)
    append(token)
    append(sequence)
    append(now)
    append(generation)
    append(UInt32(samples.count / 4))
    packet.append(samples)
    let data = packet as CFData
    var ref = Unmanaged.passUnretained(data)
    var a = VoiceHAL.address(VoiceHAL.command)
    failure = withExtendedLifetime(data) {
      AudioObjectSetPropertyData(plugin, &a, 0, nil, UInt32(MemoryLayout.size(ofValue: ref)), &ref)
    }
    return failure == noErr
  }

  func state() -> (published: Bool, requested: Bool, generation: UInt32)? {
    var a = VoiceHAL.address(VoiceHAL.command), result: Unmanaged<CFData>?
    var n = UInt32(MemoryLayout.size(ofValue: result))
    guard AudioObjectGetPropertyData(plugin, &a, 0, nil, &n, &result) == noErr,
          let buffer = result?.takeRetainedValue(), CFGetTypeID(buffer) == CFDataGetTypeID(),
          CFDataGetLength(buffer) == 16, let bytes = CFDataGetBytePtr(buffer) else { return nil }
    let ptr = UnsafeRawPointer(bytes)
    guard ptr.loadUnaligned(as: UInt32.self) == VoiceHAL.version else { return nil }
    return (ptr.loadUnaligned(fromByteOffset: 4, as: UInt32.self) != 0,
            ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self) == 1,
            ptr.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
  }
  func publish() -> Bool {
    guard !active, send(.open) else { return false }
    active = true
    lastPulse = mach_continuous_time()
    return true
  }
  func renew() -> Bool {
    let now = mach_continuous_time()
    guard active else { return false }
    if now - lastPulse < 185 * VoiceHAL.millisecond { return true }
    guard send(.renew) else { return false }
    lastPulse = now
    return true
  }
  func submit(_ mono: Data, generation: UInt32) -> Bool {
    active && send(.samples, generation, mono)
  }
  func end() {
    if active { active = false; send(.close) }
  }
  deinit { end() }
}
#endif

#if BR_VOICE_HELPER
import AppKit
import Security

@main private enum VoiceHelper {
  #if BR_DISPLAY_WHITE
  static let ownerID = "org.blackremote.community.client"
  #else
  static let ownerID = "org.blackremote.community.host"
  #endif
  static func isPipe(_ fd: Int32) -> Bool {
    var s = stat()
    return fstat(fd, &s) == 0 && s.st_mode & S_IFMT == S_IFIFO
  }
  static func permitted(_ parent: pid_t) -> Bool {
    guard parent > 1, isPipe(STDIN_FILENO), isPipe(STDOUT_FILENO),
          let app = NSRunningApplication(processIdentifier: parent), app.bundleIdentifier == ownerID,
          let path = app.bundleURL?.appendingPathComponent("Contents/Helpers/BlackRemoteVoice"),
          VoiceExecutable.valid(URL(fileURLWithPath: CommandLine.arguments[0])),
          FileManager.default.contentsEqual(atPath: path.path, andPath: CommandLine.arguments[0])
    else { return false }
    var code: SecCode?, myself: SecCode?, req: SecRequirement?, details: CFDictionary?, signed: SecStaticCode?
    let guest = [kSecGuestAttributePid as String: NSNumber(value: parent)] as CFDictionary
    guard SecCodeCopyGuestWithAttributes(nil, guest, [], &code) == errSecSuccess, let code,
          SecCodeCopySelf([], &myself) == errSecSuccess, let myself,
          SecCodeCopyStaticCode(myself, [], &signed) == errSecSuccess, let signed,
          SecCodeCopySigningInformation(signed, SecCSFlags(rawValue: kSecCSSigningInformation), &details) == errSecSuccess,
          let team = (details as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          !team.isEmpty, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) })
    else { return false }
    let policy = "anchor apple generic and identifier \"\(ownerID)\" and certificate leaf[subject.OU] = \"\(team)\""
    return SecRequirementCreateWithString(policy as CFString, [], &req) == errSecSuccess &&
           SecCodeCheckValidity(code, [], req) == errSecSuccess
  }

  static func main() {
    let parent = getppid()
    guard CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--voice",
          permitted(parent), getppid() == parent else { return }
    defer { VoiceExecutable.remove(URL(fileURLWithPath: CommandLine.arguments[0])) }
    _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
    // The first pulse is the parent's live authorization. A process launch alone grants nothing.
    var header = [UInt8](repeating: 0, count: 12)
    var wait = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    guard Darwin.poll(&wait, 1, 800) > 0, wait.revents & Int16(POLLHUP) == 0,
          Darwin.read(STDIN_FILENO, &header, header.count) == 12,
          header.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == 0 else { return }
    var pulse = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
    let now = mach_continuous_time()
    guard pulse <= now, now - pulse < 650 * VoiceHAL.millisecond,
          let lease = VoiceLease(), let saved = VoiceHAL.current, let previous = VoiceHAL.uid(saved),
          previous != VoiceHAL.deviceUID, getppid() == parent, lease.publish() else { return }
    defer {
      VoiceHAL.restore(previous)
      lease.end()
    }
    var id: UInt32?
    for _ in 0..<75 {
      guard getppid() == parent else { return }
      if let mic = VoiceHAL.microphone { id = mic; break }
      usleep(8_000)
    }
    guard let id, getppid() == parent, VoiceHAL.current == saved,
          mach_continuous_time() - pulse < 700 * VoiceHAL.millisecond,
          Darwin.poll(&wait, 1, 0) >= 0, wait.revents & Int16(POLLHUP) == 0,
          lease.renew(), VoiceHAL.select(id) else { return }
    // Selection and an application reading the input are separate events.
    // Only the latter authorizes capture on the paired Mac.
    var assigned: UInt8 = 2
    guard Darwin.write(STDOUT_FILENO, &assigned, 1) == 1 else { return }
    var pending = Data(), bytes = [UInt8](repeating: 0, count: 8192)
    var requested = false, generation: UInt32 = 0, lastCheck: UInt64 = 0
    var since: UInt64 = 0
    while getppid() == parent {
      let r = Darwin.poll(&wait, 1, 30)
      if r < 0 && errno == EINTR { continue }
      guard r >= 0, wait.revents & Int16(POLLHUP | POLLERR | POLLNVAL) == 0 else { return }
      let t = mach_continuous_time()
      guard t - pulse < 760 * VoiceHAL.millisecond else { return }
      if t - lastCheck >= 25 * VoiceHAL.millisecond {
        guard lease.renew(), let s = lease.state(), s.published else { return }
        lastCheck = t
        if s.requested != requested || s.generation != generation {
          if s.requested != requested {
            var b: UInt8 = s.requested ? 1 : 0
            guard Darwin.write(STDOUT_FILENO, &b, 1) == 1 else { return }
          }
          requested = s.requested
          generation = s.generation
          since = t
        }
      }
      if r == 0 { continue }
      let n = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
      guard n > 0 else { return }
      pending.append(contentsOf: bytes.prefix(n))
      while pending.count >= 12 {
        let (length, stamp) = pending.withUnsafeBytes {
          (Int($0.loadUnaligned(as: UInt32.self)), $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
        }
        guard length <= 3840, length % 4 == 0 else { return }
        if pending.count < 12 + length { break }
        let now = mach_continuous_time()
        guard stamp <= now else { return }
        if length == 0 { pulse = max(pulse, stamp) }
        else if requested, stamp >= since, now - stamp <= 100 * VoiceHAL.millisecond {
          guard lease.submit(Data(pending.dropFirst(12).prefix(length)), generation: generation) else { return }
        }
        pending.removeFirst(12 + length)
      }
    }
  }
}
#elseif !BR_VOICE_CHECK
// One serial queue owns the helper's pipes. No HAL operation, process launch,
// pipe write or exit wait blocks the input/rendering thread.
final class RemoteMicrophone {
  private static let control = DispatchQueue(label: "org.blackremote.community.mic", qos: .userInitiated)
  private static let log = Logger(subsystem: "BlackRemote", category: "VoiceRoute")
  private enum Report {
    case assigned
    case demand(Bool)
    case ended(String?, Bool)
  }
  // No device identity, process information, samples or text in the log.
  private func note(_ code: Int) {
    Self.log.notice("Route \(code, privacy: .public)")
  }
  private final class Session {
    let process = Process(), input = Pipe(), output = Pipe()
    var stream: DispatchSourceRead?
    var previous: String?
    var ended = false
    var launched = false
    var assigned = false
    var report: ((Report) -> Void)?

    func begin(_ stamp: UInt64, matching original: String?) {
      previous = original
      guard !ended, let route = VoiceHAL.current, let saved = VoiceHAL.uid(route),
            saved != VoiceHAL.deviceUID else { finish(); return }
      guard original == nil || original == saved else { finish(recoverable: false); return }
      previous = saved
      guard let executable = VoiceExecutable.stage() else { finish(); return }
      process.executableURL = executable
      guard VoiceHAL.current == route, mach_continuous_time() - stamp < 600 * VoiceHAL.millisecond
      else { finish(); return }
      process.arguments = ["--voice"]
      process.standardError = FileHandle.nullDevice
      process.standardInput = input
      process.standardOutput = output
      process.terminationHandler = { [weak self] _ in control.async { [weak self] in self?.finish() } }
      let fd = input.fileHandleForWriting.fileDescriptor
      _ = fcntl(fd, F_SETNOSIGPIPE, 1)
      _ = fcntl(fd, F_SETFL, O_NONBLOCK)
      do { try process.run(); launched = true } catch { finish(); return }
      let readFD = output.fileHandleForReading.fileDescriptor
      let reader = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: control)
      stream = reader
      reader.setEventHandler { [weak self] in
        guard let self, !self.ended else { return }
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = Darwin.read(readFD, &bytes, bytes.count)
        guard count > 0 else { self.finish(); return }
        for byte in bytes.prefix(count) {
          switch byte {
          case 2 where !self.assigned:
            self.assigned = true
            self.report?(.assigned)
          case 0, 1:
            guard self.assigned else { self.finish(recoverable: false); return }
            self.report?(.demand(byte == 1))
          default: self.finish(recoverable: false); return
          }
        }
      }
      reader.setCancelHandler { [handle = output.fileHandleForReading] in try? handle.close() }
      reader.resume()
      write(Data(), stamp)
    }

    func write(_ mono: Data, _ stamp: UInt64) {
      guard !ended, process.isRunning else { return }
      let age = mach_continuous_time() - stamp
      guard age <= (mono.isEmpty ? 600 : 100) * VoiceHAL.millisecond else { return }
      var frame = Data(capacity: 12 + mono.count)
      withUnsafeBytes(of: UInt32(mono.count)) { frame.append(contentsOf: $0) }
      withUnsafeBytes(of: stamp) { frame.append(contentsOf: $0) }
      frame.append(mono)
      let fd = input.fileHandleForWriting.fileDescriptor
      let ok = frame.withUnsafeBytes { raw -> Bool in
        var position = 0
        while position < raw.count {
          let n = Darwin.write(fd, raw.baseAddress!.advanced(by: position), raw.count - position)
          if n < 0 && errno == EINTR { continue }
          if n < 0 && errno == EAGAIN && position == 0 { return true }
          guard n > 0 else { return false }
          position += n
        }
        return true
      }
      if !ok { finish() }
    }

    func finish(recoverable: Bool = true) {
      guard !ended else { return }
      ended = true
      report?(.demand(false))
      stream?.cancel()
      stream = nil
      try? input.fileHandleForWriting.close()
      // EOF normally restores the route inside the helper. Cover helper death
      // independently, before the server's own expiry removes the endpoint.
      let until = mach_continuous_time() + 450 * VoiceHAL.millisecond
      while process.isRunning && mach_continuous_time() < until { usleep(6_000) }
      // Only restore a route that this helper could have selected. Never
      // take over an input that was chosen after the original request.
      let owned = launched && previous != nil && VoiceHAL.current.flatMap(VoiceHAL.uid) == VoiceHAL.deviceUID
      if let previous, owned { VoiceHAL.restore(previous) }
      if !process.isRunning, let staged = process.executableURL { VoiceExecutable.remove(staged) }
      let retry = recoverable && !process.isRunning && (!assigned || owned)
      report?(.ended(previous, retry))
      report = nil
    }
  }

  private var current: Session?
  private var pulse: DispatchSourceTimer?
  private var demand: ((Bool) -> Void)?
  private var requested = false
  private let active: () -> Bool
  init(whileActive: @escaping () -> Bool) { active = whileActive }

  func start(_ onDemand: @escaping (Bool) -> Void) {
    dispatchPrecondition(condition: .onQueue(.main))
    guard current == nil, active() else { return }
    demand = onDemand
    launch(0, original: nil)
  }
  private func launch(_ attempt: Int, original: String?) {
    let session = Session()
    current = session
    session.report = { [weak self, weak session] event in
      DispatchQueue.main.async { [weak self, weak session] in
        guard let self, let session, self.current === session else { return }
        switch event {
        case .assigned:
          self.note(1)
        case .demand(let value):
          guard self.requested != value, !value || self.active() else { return }
          self.requested = value
          self.note(value ? 2 : 3)
          self.demand?(value)
        case .ended(let previous, let retry):
          self.pulse?.cancel()
          self.pulse = nil
          guard self.active() else { return }
          self.note(0)
          // One short retry and one beyond the previous lease's 950 ms
          // expiry. A stop, peer change or user-selected route cancels both.
          guard retry, attempt < 2 else { return }
          let delay: DispatchTimeInterval = .milliseconds(attempt == 0 ? 240 : 1050)
          DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak session] in
            guard let self, let session, self.current === session, self.active() else { return }
            self.launch(attempt + 1, original: previous)
          }
        }
      }
    }
    let stamp = mach_continuous_time()
    Self.control.async { session.begin(stamp, matching: original) }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    pulse = timer
    timer.schedule(deadline: .now() + .milliseconds(180), repeating: .milliseconds(180),
                   leeway: .milliseconds(15))
    timer.setEventHandler { [weak self, weak session] in
      guard let self, let session, self.current === session else { return }
      let t = mach_continuous_time()
      Self.control.async { session.write(Data(), t) }
    }
    timer.resume()
  }

  func push(_ mono: Data) {
    dispatchPrecondition(condition: .onQueue(.main))
    guard requested, let session = current, (4...3840).contains(mono.count), mono.count % 4 == 0 else { return }
    let t = mach_continuous_time()
    Self.control.async { session.write(mono, t) }
  }
  func stop() {
    dispatchPrecondition(condition: .onQueue(.main))
    let old = current, callback = demand, wasRequested = requested
    current = nil
    demand = nil
    requested = false
    pulse?.cancel()
    pulse = nil
    if let old { Self.control.async { old.finish() } }
    if wasRequested { note(3); callback?(false) }
  }
  deinit {
    pulse?.cancel()
    if let old = current { Self.control.async { old.finish() } }
  }
}
#endif
