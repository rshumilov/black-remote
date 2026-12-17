import AppKit
import ApplicationServices

// The WindowServer can realign a title bar with another window, then keep
// a new grip point when several real pointer positions arrive together.
// Pin the focused standard window while its movement is confirmed. All
// reads are off the input queue. Never select a window by name or index.
final class WindowLanding {
  private let application: AXUIElement
  private let window: AXUIElement
  private let pid: pid_t
  private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element,name as CFString,&result) == .success else {
      return nil
    }
    return result
  }
  private static func focused(_ app: AXUIElement) -> AXUIElement? {
    guard let v=value(app,kAXFocusedWindowAttribute),
          CFGetTypeID(v) == AXUIElementGetTypeID() else {return nil}
    return (v as! AXUIElement)
  }
  private func geometry<T>(_ v: CFTypeRef?, _ type: AXValueType, _ item: inout T) -> Bool {
    guard let v, CFGetTypeID(v)==AXValueGetTypeID() else {return false}
    let ax=v as! AXValue
    return AXValueGetType(ax)==type && withUnsafeMutablePointer(to:&item) {p in
      AXValueGetValue(ax,type,UnsafeMutableRawPointer(p))
    }
  }
  private func sameSize(_ expected: CGSize) -> Bool {
    var size=CGSize.zero
    return geometry(Self.value(window,kAXSizeAttribute),.cgSize,&size)
      && abs(size.width-expected.width)<1 && abs(size.height-expected.height)<1
  }
  init?(owner: pid_t, size: CGSize) {
    guard AXIsProcessTrusted() else {return nil}
    let app=AXUIElementCreateApplication(owner)
    guard AXUIElementSetMessagingTimeout(app,0.080) == .success,
          let item=Self.focused(app),
          AXUIElementSetMessagingTimeout(item,0.080) == .success else {return nil}
    pid=owner
    application=app
    window=item
    var canSet=DarwinBoolean(false)
    guard Self.value(item,kAXRoleAttribute) as? String == kAXWindowRole,
          Self.value(item,kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
          AXUIElementIsAttributeSettable(item,kAXPositionAttribute as CFString,&canSet) == .success,
          canSet.boolValue, sameSize(size),
          AXUIElementSetMessagingTimeout(app,0.030) == .success,
          AXUIElementSetMessagingTimeout(item,0.025) == .success else {return nil}
  }
  func focusedFrame() -> CGRect? {
    var p=CGPoint.zero,size=CGSize.zero
    var values:CFArray?
    let names=[kAXPositionAttribute,kAXSizeAttribute,kAXMinimizedAttribute,
               kAXModalAttribute,"AXFullScreen"]
    guard let current=Self.focused(application),CFEqual(window,current),
          AXUIElementCopyMultipleAttributeValues(window,names as CFArray,[],&values) == .success,
          let a=values as? [AnyObject],a.count==names.count,a[2] as? Bool == false,
          a[3] as? Bool != true,a[4] as? Bool != true,
          geometry(a[0],.cgPoint,&p),geometry(a[1],.cgSize,&size),
          p.x.isFinite,p.y.isFinite,size.width.isFinite,size.height.isFinite,
          size.width>0,size.height>0 else {return nil}
    return CGRect(origin:p,size:size)
  }
  // Called once on the main queue immediately after the final ownership
  // check. A timed-out request can still take effect in the target app.
  // Keep it distinct from a refusal and never repeat the write.
  func place(_ p:CGPoint) -> AXError {
    var point=p
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          let value=AXValueCreate(.cgPoint,&point) else {return .failure}
    return AXUIElementSetAttributeValue(window,kAXPositionAttribute as CFString,value)
  }
}
