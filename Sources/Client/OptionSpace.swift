import AppKit
import ApplicationServices

// A system shortcut can be claimed before NSApplication.sendEvent. Only
// own Option-Space in the foreground viewer. Never register a global hotkey
// that would conflict with the local binding between sessions.
final class OptionSpace {
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  private var held = false
  var deliver: ((Bool, CGEventFlags) -> Bool)?

  func activate(_ active: Bool) {
    if !active { stop(); return }
    if let port {
      if !CGEvent.tapIsEnabled(tap:port) { CGEvent.tapEnable(tap:port,enable:true) }
      return
    }
    let mask = (CGEventMask(1)<<CGEventType.keyDown.rawValue) |
               (CGEventMask(1)<<CGEventType.keyUp.rawValue)
    let callback: CGEventTapCallBack = { _, type, event, context in
      guard let context else {return Unmanaged.passUnretained(event)}
      let shortcut=Unmanaged<OptionSpace>.fromOpaque(context).takeUnretainedValue()
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        let release=shortcut.held
        shortcut.held=false
        DispatchQueue.main.async { [weak shortcut] in
          guard let shortcut,let port=shortcut.port else{return}
          if release {_=shortcut.deliver?(false,[])}
          if type == .tapDisabledByTimeout {CGEvent.tapEnable(tap:port,enable:true)}
        }
      } else if event.getIntegerValueField(.keyboardEventKeycode)==49,
                shortcut.handle(type,event) {return nil}
      return Unmanaged.passUnretained(event)
    }
    guard let port=CGEvent.tapCreate(tap:.cgSessionEventTap,place:.headInsertEventTap,
          options:.defaultTap,eventsOfInterest:mask,callback:callback,
          userInfo:Unmanaged.passUnretained(self).toOpaque()) else{return}
    self.port=port
    let source=CFMachPortCreateRunLoopSource(kCFAllocatorDefault,port,0)
    self.source=source
    CFRunLoopAddSource(CFRunLoopGetMain(),source,.commonModes)
    CGEvent.tapEnable(tap:port,enable:true)
  }
  private func handle(_ type:CGEventType,_ event:CGEvent)->Bool {
    if type == .keyUp {
      guard held else{return false}
      held=false
      _=deliver?(false,event.flags)
      return true
    }
    if held {return true}
    let match:CGEventFlags=[.maskAlternate,.maskCommand,.maskControl,.maskShift,.maskSecondaryFn]
    guard type == .keyDown,event.flags.intersection(match) == .maskAlternate,
          event.getIntegerValueField(.keyboardEventAutorepeat)==0 else{return false}
    held=deliver?(true,event.flags)==true
    return held
  }
  func stop() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(),source,.commonModes) }
    if let port { CFMachPortInvalidate(port) }
    source=nil;port=nil;held=false
  }
  deinit {stop()}
}
