import Foundation
import ServiceManagement

// Reopen an existing pair on each ordinary launch. Stop and Quit cancel
// pending work for this process, without carrying state into the next login.
struct SharingStartup {
  private static let loginKey = "LoginItemConfigured"
  private static let delays: [TimeInterval] = [0.5, 1, 2, 4, 8, 15, 30]
  private(set) var pending = false
  private var retries = 0
  private(set) var waitingForRole = false

  mutating func begin(arguments: [String], invitation: Bool) {
    self = SharingStartup()
    let options = Set(arguments.dropFirst())
    let manual: Set<String> = ["--preflight", "--check-embedded-pair", "--permissions-only",
                               "--sharing-settings", "--report", "--check-tap", "--check-window-control"]
    pending = !invitation && options.isDisjoint(with: manual)
  }

  mutating func available(_ canHost: Bool) -> Bool {
    guard pending else { return false }
    waitingForRole = !canHost
    return canHost
  }

  mutating func nextDelay() -> TimeInterval? {
    guard pending, retries < Self.delays.count else { return nil }
    defer { retries += 1 }
    return Self.delays[retries]
  }

  mutating func cancel() { self = SharingStartup() }

  // Set up the ordinary login item once, never a keep-alive job. Respect
  // a subsequent change in System Settings. Staged copies cannot enroll.
  static func configureLoginIfNeeded() {
    let defaults = UserDefaults.standard
    guard !defaults.bool(forKey: loginKey), let id = Bundle.main.bundleIdentifier else { return }
    let name: String
    switch id {
    case "org.blackremote.community.host": name = "Black Remote Host.app"
    case "org.blackremote.community.client": name = "Black Remote.app"
    default: return
    }
    let installed = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Applications", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    guard Bundle.main.bundleURL.resolvingSymlinksInPath().path == installed.resolvingSymlinksInPath().path else { return }
    let login = SMAppService.mainApp
    if login.status == .notRegistered {
      do { try login.register() } catch { return }
    }
    if login.status == .enabled || login.status == .requiresApproval {
      defaults.set(true, forKey: loginKey)
    }
  }
}
