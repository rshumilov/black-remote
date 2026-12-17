import AppKit

// Policy checks use numbers only. No events are generated or posted.
@main enum TestLocalPriority {
  static func main() throws {
    var counts = [0, 0]
    for raw in 1...5 {
      let group = LocalOrigin.Group(rawValue: raw)!
      for value in 0...5 {
        let owner = LocalOrigin.Owner(rawValue: value)!
        for state: Int64 in [-1, 0, 1, 304089172] {
          for mark in [true, false] {
            for voice in [true, false] {
              for task in [true, false] {
                let one = LocalOrigin(group: group, owner: owner, pid: 0, state: state,
                                      marked: mark, voice: voice, remoteTask: task)
                let permit = (value == 2 || value == 3) && state == 304089172 && mark &&
                  (raw == 2 || task || (voice && (raw == 3 || value == 2)))
                precondition(one.isMirror == permit)
                counts[permit ? 1 : 0] += 1
              }
            }
          }
        }
      }
    }
    precondition(counts == [931, 29])
    // The 58 interruption was flags 225, owner 2. A genuine mouse
    // motion or another app must still stop control for the same task.
    let flags = 225
    let group = LocalOrigin.Group(rawValue: flags & 15)!
    for owner in [LocalOrigin.Owner.launcher, .jump, .other, .system] {
      for source: Int64 in [1, 304089172] {
        let trace = LocalOrigin(group: group, owner: owner, pid: 0, state: source,
          marked: flags & 64 != 0, voice: flags & 128 != 0, remoteTask: false)
        precondition(trace.isMirror == (owner == .launcher && source > 1))
      }
    }
    for key: UInt16 in [36, 76, 53] { precondition(LauncherInput.editorCommand(key, flags: [])) }
    for key: UInt16 in [6, 7, 8, 9] {
      precondition(LauncherInput.editorCommand(key, flags: [.maskCommand]))
      precondition(!LauncherInput.editorCommand(key, flags: []))
    }
    precondition(!LauncherInput.editorCommand(49, flags: [.maskAlternate]))
    for name in ["Send", " Send Message ", "Отправить", "Надіслати"] {
      precondition(LauncherInput.sendLabel(name))
    }
    for name in ["", "Start voice", "Stop", "Send audio", "Cancel send", "Resend", "Mic"] {
      precondition(!LauncherInput.sendLabel(name))
    }
    print("Priority, local", counts[0], "marked mirrors", counts[1], "command policy OK")
    for path in CommandLine.arguments.dropFirst() {
      let rows = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
      var mirrors = 0
      for line in rows {
        let fields = line.split(separator: " ")
        guard fields.count == 8, let code = Int(fields[2]), let group = LocalOrigin.Group(rawValue: code),
              let state = Int64(fields[4]) else { fatalError("Invalid numeric sample") }
        let origin = LocalOrigin(group: group, owner: fields[3] == "2" ? .launcher : .other,
          pid: 0, state: state, marked: fields[5] == "1", voice: false, remoteTask: false)
        precondition(origin.isMirror == (fields[7] == "1"))
        if origin.isMirror { mirrors += 1 }
      }
      precondition(!rows.isEmpty && mirrors > 0)
      print("Recorded", rows.count, "agreed", rows.count, "mirrors", mirrors)
    }
  }
}
