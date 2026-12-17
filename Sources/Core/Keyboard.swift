import AppKit
import Carbon

// Only known Apple keyboard layouts can be selected. Never enable an input
// source, install a layout, synthesize Ctrl-Space or change preferences.
enum KeyboardSource {
  static let known = Set(["ABC", "US", "Russian", "RussianWin", "Russian-Phonetic",
    "Ukrainian", "Ukrainian-PC", "Ukrainian-QWERTY"].map { "com.apple.keylayout." + $0 })
  static func id(_ source: TISInputSource) -> String? {
    guard let ref = TISGetInputSourceProperty(source,kTISPropertyInputSourceID) else {return nil}
    return Unmanaged<CFString>.fromOpaque(ref).takeUnretainedValue() as String
  }
  static func current() -> TISInputSource? {
    TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
  }
  static var selected: String? {
    guard let current = current(), let name = id(current), known.contains(name) else { return nil }
    return name
  }
  static func enabled(_ name: String) -> TISInputSource? {
    guard known.contains(name) else {return nil}
    let predicate = [kTISPropertyInputSourceID as String: name] as CFDictionary
    guard let matches = TISCreateInputSourceList(predicate,false) else {return nil}
    let list = matches.takeRetainedValue() as! [TISInputSource]
    return list.first { id($0) == name }
  }
  static let changed = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
}

// Compose dead keys on White. Other printable characters, including multi-unit
// Unicode supplied by an input method, keep their original NSEvent value.
struct KeyComposer {
  private var state: UInt32 = 0
  private var sourceID: String?
  private var suppressed = Set<UInt16>()
  enum Output: Equatable { case pass, consume, text(String) }
  mutating func reset() { self = KeyComposer() }
  mutating func keyUp(_ key: UInt16) -> Bool { suppressed.remove(key) != nil }
  mutating func process(_ code: UInt16, flags: NSEvent.ModifierFlags, repeatKey: Bool,
                        source: TISInputSource?) -> Output {
    if repeatKey && suppressed.contains(code) { return .consume }
    suppressed.remove(code)
    guard state != 0 || flags.contains(.option) else { return .pass }
    guard flags.intersection([.control, .command, .function]).isEmpty else {
      state = 0
      return .pass
    }
    guard let source else { state = 0; return .pass }
    let name = KeyboardSource.id(source)
    if name != sourceID { state = 0; sourceID = name }
    if state != 0 && (code == 51 || code == 53) {
      state = 0
      suppressed.insert(code)
      return .consume
    }
    guard let ref = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
      state = 0
      return .pass
    }
    let data = Unmanaged<CFData>.fromOpaque(ref).takeUnretainedValue()
    let layout = UnsafeRawPointer(CFDataGetBytePtr(data)).assumingMemoryBound(to: UCKeyboardLayout.self)
    var chars = [UniChar](repeating: 0, count: 16)
    var length = 0
    let hadDeadKey = state != 0
    let result = UCKeyTranslate(layout,code,UInt16(kUCKeyActionDown),
      UInt32((flags.rawValue >> 16) & 0xff),UInt32(LMGetKbdType()),0,&state,
      chars.count,&length,&chars)
    guard result == noErr else { state = 0; return .pass }
    if state != 0 && length == 0 {
      suppressed.insert(code)
      return .consume
    }
    guard hadDeadKey && length > 0 else {return .pass}
    let text = String(decoding:chars.prefix(length),as:UTF16.self)
    return text.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) ? .pass : .text(text)
  }
}

// Save the actual original source, even when White changes several times.
// Respect a local change that took place before the release reached us.
final class SessionKeyboard {
  private var original: TISInputSource?
  private var last: String?
  private var requested: String?
  func follow(_ name: String?) {
    guard let name, KeyboardSource.known.contains(name), name != requested else {return}
    requested = name
    guard let current = KeyboardSource.current(), KeyboardSource.id(current) != name,
      let source = KeyboardSource.enabled(name) else {return}
    if TISSelectInputSource(source) == noErr {
      if original == nil { original = current }
      last = name
    }
  }
  func restore() {
    defer { original = nil; last = nil; requested = nil }
    guard let original, let last, KeyboardSource.selected == last else {return}
    _ = TISSelectInputSource(original)
  }
}
