import Foundation

@main enum SharingStartupTests {
  static func main() {
    for app in ["BlackRemote", "BlackRemoteHost"] {
      var startup = SharingStartup()
      for special in ["--preflight", "--check-tap", "--permissions-only",
                      "--sharing-settings", "--check-embedded-pair", "--report"] {
        startup.begin(arguments: [app, special], invitation: false)
        precondition(!startup.pending && !startup.available(true) && startup.nextDelay() == nil)
      }
      startup.begin(arguments: [app], invitation: true)
      precondition(!startup.pending)

      startup.begin(arguments: [app], invitation: false)
      precondition(startup.pending && startup.available(true))
      precondition(!startup.available(false) && startup.waitingForRole)
      precondition(startup.available(true) && !startup.waitingForRole)
      var count = 0
      while let time = startup.nextDelay() {
        count += 1
        precondition(time > 0 && count < 10)
      }
      precondition(count > 0 && startup.pending)
      startup.cancel()
      precondition(!startup.available(true) && startup.nextDelay() == nil)
      startup.begin(arguments: [app, "-psn_0_1234"], invitation: false)
      precondition(startup.available(true) && startup.nextDelay() != nil)
      startup.cancel()
      precondition(!startup.pending && !startup.waitingForRole)
    }
    print("PASS ordinary startup, role handoff, bounded retry, cancellation and next login on both Macs")
  }
}
