import AppKit
import ApplicationServices
import Foundation

// Main-queue state, read-only WindowServer queries on a serial worker.
// An ordinary document drag, scroll, resize or modifier never authorizes
// local window movement. We require an observed title drag of the same
// front window with the same dimensions and matching pointer displacement.
final class WindowProbe {
  // Only geometry is sampled. Use the application levels above normal and
  // below the Dock. The OS publishes transparent display-sized surfaces at
  // the Dock level as well as the cursor on its own high layer.
  private struct Cover: Equatable {
    let number:CGWindowID, owner:pid_t
    let box:DragCover
    static func list(_ info:[[String:Any]],_ screen:CGRect) -> [Cover]? {
      guard screen.width>0, screen.height>0 else { return nil }
      let dock = Int(CGWindowLevelForKey(.dockWindow))
      var result=[Cover]()
      for row in info {
        guard let level=row[kCGWindowLayer as String] as? Int,
              level>0,level<dock,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              (row[kCGWindowAlpha as String] as? Double ?? 0)>0.01 else {continue}
        guard let number=row[kCGWindowNumber as String] as? UInt32,
              let owner=row[kCGWindowOwnerPID as String] as? Int32,
              let bounds=row[kCGWindowBounds as String] as? [String:Any],
              let frame=CGRect(dictionaryRepresentation:bounds as CFDictionary) else {return nil}
        let visible=frame.intersection(screen)
        if visible.isEmpty { continue }
        let rect=DragCover(x:(visible.minX-screen.minX)/screen.width,
                           y:(visible.minY-screen.minY)/screen.height,
                           width:visible.width/screen.width,height:visible.height/screen.height)
        guard rect.valid, result.count<4 else { return nil }
        result.append(Cover(number:number,owner:owner,box:rect))
      }
      return result
    }
  }
  private struct Window {
    let number: CGWindowID, owner: pid_t, frame: CGRect
    var covers=[Cover]()
    init?(_ row: [String:Any]) {
      guard let number=row[kCGWindowNumber as String] as? UInt32,
            let pid=row[kCGWindowOwnerPID as String] as? Int32,
            let bounds=row[kCGWindowBounds as String] as? [String:Any],
            let frame=CGRect(dictionaryRepresentation:bounds as CFDictionary),
            row[kCGWindowLayer as String] as? Int == 0,
            row[kCGWindowIsOnscreen as String] as? Bool == true,
            row[kCGWindowAlpha as String] as? Double ?? 0 > 0.99,
            pid != getpid(), !frame.isEmpty else {return nil}
      self.number=number; owner=pid; self.frame=frame
    }
    static func front(_ p: CGPoint, screen:CGRect?=nil) -> Window? {
      guard let list=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                                kCGNullWindowID) as? [[String:Any]] else {return nil}
      for row in list {
        // WindowServer can insert a display-sized layer at level 20.
        // Only normal application windows participate in a title drag.
        guard row[kCGWindowLayer as String] as? Int == 0,
              let bounds=row[kCGWindowBounds as String] as? [String:Any],
              let r=CGRect(dictionaryRepresentation:bounds as CFDictionary),r.contains(p),
              row[kCGWindowAlpha as String] as? Double ?? 0 > 0.1 else {continue}
        guard var window=Window(row) else { return nil }
        if let screen {
          guard let covers=Cover.list(list,screen) else {return nil}
          window.covers=covers
        }
        return window
      }
      return nil
    }
    func bounds(on screen:CGRect) -> DragBounds? {
      var box=DragBounds(x:(frame.minX-screen.minX)/screen.width,
                         y:(frame.minY-screen.minY)/screen.height,
                         width:frame.width/screen.width,height:frame.height/screen.height)
      if !covers.isEmpty {box.covers=covers.map { $0.box }}
      return box.valid ? box:nil
    }
    func moved() -> CGRect? {
      guard let list=CGWindowListCopyWindowInfo(.optionIncludingWindow,number) as? [[String:Any]],
            list.count==1,let current=Window(list[0]),current.owner==owner,
            current.number==number,current.frame.size==frame.size else {return nil}
      return current.frame
    }
    func unobstructedFrame(_ screen:CGRect) -> CGRect? {
      guard let list=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                                                kCGNullWindowID) as? [[String:Any]],
            Cover.list(list,screen)==covers,
            let row=list.first(where:{($0[kCGWindowNumber as String] as? UInt32)==number}),
            let current=Window(row), current.owner==owner,
            current.frame.size==frame.size else {return nil}
      return current.frame
    }
  }
  private final class Gesture {
    let id, epoch: UInt64
    let screen: CGRect, start: CGPoint, time=now()
    var selected: Window?
    var points=[CGPoint]()
    var checking=false
    var checkAgain=false
    var settlingReads=0, initialReads=0
    var firstEcho=false, freshEcho=false
    var prepared:(hit:Double,sent:Double)?
    var confirmed=false
    // Start time of the latest matching WindowServer observation. A slow
    // query must not turn a stale surface into a fresh grip confirmation.
    var observedAt = -Double.infinity
    var beganMoving:Double?
    var landing:WindowLanding?
    var travel:CGFloat=0
    var release:(id:UInt64,point:CGPoint,time:Double)?
    var checkingRelease=false
    var hoverID:UInt64?
    var hoverPoints=[CGPoint]()
    init(_ p: CGPoint, _ screen: CGRect, _ epoch: UInt64, _ id: UInt64) {
      start=p; self.screen=screen; self.epoch=epoch; self.id=id
    }
  }
  var candidate: ((DragBounds,UInt64,UInt64)->Bool)?
  var confirmed: ((DragBounds,UInt64,UInt64)->Void)?
  var invalidated: ((UInt64,UInt64)->Void)?
  var landing: ((Bool,UInt64,UInt64,Double?)->Void)?
  var mayFinish: ((UInt64,UInt64)->Bool)?
  var measured: ((Int,Double,Double)->Void)?
  private var active: Gesture?
  func holding(epoch:UInt64,press:UInt64) -> Bool {
    guard let g=active, g.confirmed, g.epoch==epoch, g.id==press,
          g.release==nil, g.landing != nil, let selected=g.selected,
          NSWorkspace.shared.frontmostApplication?.processIdentifier==selected.owner,
          CGDisplayBounds(CGMainDisplayID())==g.screen else { return false }
    // A delayed reply may only extend visual tracking of the same window.
    // Reuse the ongoing 65 ms observations. Never read AX on a ping.
    let age=now()-g.observedAt
    let recent=age>=0 && age<0.165
    if age.isFinite {measured?(24,age*1000,recent ? 1:0)}
    return recent
  }
  private let worker=DispatchQueue(label:"BlackRemote.window.geometry",qos:.userInitiated)
  // A pending surface check polls the complete window stack. Never queue
  // inspection of the button-up behind that expensive, now obsolete read.
  private let releaseWorker=DispatchQueue(label:"BlackRemote.window.release",qos:.userInteractive)
  func cancel() {
    let old=active
    active=nil
    if let old,old.landing != nil {landing?(false,old.epoch,old.id,nil)}
  }
  func observe(_ s:Stroke,epoch:UInt64,id:UInt64) {
    guard s.button==0, s.flags & (CGEventFlags.maskCommand.rawValue | CGEventFlags.maskControl.rawValue |
               CGEventFlags.maskShift.rawValue | CGEventFlags.maskAlternate.rawValue) == 0 else {cancel();return}
    switch s.action {
    case .down:
      cancel()
      guard s.clicks==1 else {return}
      let screen=CGDisplayBounds(CGMainDisplayID())
      let p=CGPoint(x:screen.minX+s.x*(screen.width-1),y:screen.minY+s.y*(screen.height-1))
      let gesture=Gesture(p,screen,epoch,id)
      active=gesture
      worker.async { [weak self,weak gesture] in
        let window=Window.front(p,screen:screen)
        DispatchQueue.main.async {
          guard let self,let gesture,self.active===gesture else {return}
          guard let window, DragBounds.visible(window.frame,in:screen),
                p.y-window.frame.minY >= 4, p.y-window.frame.minY <= 72,
                p.x-window.frame.minX > 12, window.frame.maxX-p.x > 12 else {self.cancel();return}
          gesture.selected=window
          self.check(gesture)
          // Reuse this one title hit. A late read must not compete with
          // confirmation after the window has already begun to move.
          let at=now()
          if gesture.beganMoving==nil,at-gesture.time<0.125,
             let box=window.bounds(on:screen),
             self.candidate?(box,gesture.epoch,gesture.id)==true {
            if self.measured != nil {gesture.prepared=(at,now())}
          }
        }
      }
    case .drag:
      guard let g=active, g.epoch==epoch,g.release==nil,
            g.confirmed || now()-g.time<4 else {cancel();return}
      let point=CGPoint(x:g.screen.minX+s.x*(g.screen.width-1)-g.start.x,
                        y:g.screen.minY+s.y*(g.screen.height-1)-g.start.y)
      g.points.append(point)
      g.travel=max(g.travel,hypot(point.x,point.y))
      if g.beganMoving==nil,abs(point.x)+abs(point.y)>4 {g.beganMoving=now()}
      if g.points.count>24 {g.points.removeFirst()}
      if !g.confirmed {check(g)}
    case .move:
      // The user can move on after releasing the button. Keep the drop
      // coordinate immutable and recognize only the same client's hovers.
      guard let g=active,g.epoch==epoch,g.release != nil else {cancel();return}
      g.hoverID=id
      g.hoverPoints.append(CGPoint(x:g.screen.minX+s.x*(g.screen.width-1),
                                   y:g.screen.minY+s.y*(g.screen.height-1)))
      if g.hoverPoints.count>24 {g.hoverPoints.removeFirst()}
    case .up:
      guard let g=active,g.epoch==epoch,g.confirmed,g.travel>=12,g.release==nil,
            let last=g.points.last,g.landing != nil else {cancel();return}
      let p=CGPoint(x:g.screen.minX+s.x*(g.screen.width-1),y:g.screen.minY+s.y*(g.screen.height-1))
      guard hypot(p.x-g.start.x-last.x,p.y-g.start.y-last.y)<2 else {cancel();return}
      g.release=(id,p,now())
      DispatchQueue.main.asyncAfter(deadline:.now()+0.23) { [weak self,weak g] in
        if let self,let g,self.active===g {self.cancel()}
      }
    default: cancel()
    }
  }
  // The echo is a scheduling hint only. The session tap never inspects
  // WindowServer or waits for the worker. A matching window displacement
  // remains mandatory even if an event was already posted and echoed.
  func firstDragEcho(at point:CGPoint) {
    guard let g=active,!g.confirmed,!g.firstEcho,g.release==nil,
          g.beganMoving != nil,let p=g.points.last,abs(p.x)+abs(p.y)>4 else {return}
    let dx=point.x-g.start.x,dy=point.y-g.start.y
    guard abs(dx)+abs(dy)>4,
          g.points.contains(where:{abs($0.x-dx)<=1 && abs($0.y-dy)<=1}) else {return}
    g.firstEcho=true
    g.freshEcho=true
    check(g)
  }
  private func check(_ gesture:Gesture) {
    guard let selected=gesture.selected, !gesture.confirmed,
          let p=gesture.points.last, abs(p.x)+abs(p.y)>4 else {return}
    if gesture.checking {gesture.checkAgain=true;return}
    gesture.checking=true
    gesture.checkAgain=false
    let display=gesture.screen
    // Probe promptly on the first displacement. If WindowServer had
    // not yet processed it, the first echo can trigger one fast retry.
    let prompt = gesture.initialReads==0 || gesture.freshEcho
    gesture.initialReads+=1
    gesture.freshEcho=false
    let delay=prompt ? 0.0:(gesture.settlingReads==0 ? 0.004:0.012)
    worker.asyncAfter(deadline:.now()+delay,qos:prompt ? .userInteractive:.userInitiated) { [weak self,weak gesture] in
      guard gesture != nil else {return}
      let began=now()
      let moved=selected.unobstructedFrame(display)
      DispatchQueue.main.async {
        guard let self,let gesture,self.active===gesture,gesture.release==nil else {return}
        gesture.checking=false
        let r=selected.frame, screen=gesture.screen
        guard let moved,DragBounds.visible(moved,in:screen) else {self.cancel();return}
        let dx=moved.minX-r.minX,dy=moved.minY-r.minY
        guard abs(dx)+abs(dy)>4,
              gesture.points.contains(where:{abs(dx-$0.x)<=3 && abs(dy-$0.y)<=3}) else {
          // A small deliberate move followed by a pause may have only
          // one event. AppKit need not have drawn it by the first read.
          // Never promote a press without the usual optical agreement.
          if gesture.checkAgain {
            gesture.settlingReads=0
            self.check(gesture)
          } else if gesture.settlingReads<2,let began=gesture.beganMoving,now()-began<0.125 {
            gesture.settlingReads+=1
            self.check(gesture)
          }
          return
        }
        guard let box=selected.bounds(on:screen) else {self.cancel();return}
        gesture.confirmed=true
        gesture.observedAt=began
        let t=now()
        self.measured?(20,(t-gesture.time)*1000,(t-(gesture.beganMoving ?? t))*1000)
        self.confirmed?(box,gesture.epoch,gesture.id)
        if let measured=self.measured {
          let sent=now()
          if let hint=gesture.prepared {
            measured(26,(hint.hit-gesture.time)*1000,(hint.sent-hint.hit)*1e6)
          }
          measured(27,Double(gesture.initialReads),(sent-t)*1e6)
        }
        self.watchSurfaces(gesture,selected)
        self.pin(gesture,attempt:0)
      }
    }
  }

  // A panel can open, close or move independently. Never project it using
  // a stale cutout. Do not poll WindowServer for idle desktop sessions.
  private func watchSurfaces(_ gesture:Gesture,_ window:Window) {
    let screen=gesture.screen
    worker.asyncAfter(deadline:.now()+0.065) { [weak self,weak gesture] in
      guard gesture != nil else {return}
      let began=now()
      let frame=window.unobstructedFrame(screen)
      DispatchQueue.main.async {
        guard let self,let gesture,self.active===gesture,gesture.release==nil else {return}
        if let frame {
          gesture.observedAt = DragBounds.visible(frame,in:screen) ? began : -.infinity
          self.watchSurfaces(gesture,window)
        } else {
          self.invalidated?(gesture.epoch,gesture.id)
          self.cancel()
        }
      }
    }
  }

  // Some applications only answer accessibility queries between tracking
  // events. Retry the read for the same live gesture, never a failed write.
  private func pin(_ gesture:Gesture,attempt:Int) {
    guard active===gesture,gesture.confirmed,gesture.release==nil,gesture.landing==nil,
          let selected=gesture.selected else {return}
    worker.async { [weak self,weak gesture] in
      guard gesture != nil,AXIsProcessTrusted(),
            attempt==0 || selected.moved() != nil else {return}
      let item=WindowLanding(owner:selected.owner,size:selected.frame.size)
      DispatchQueue.main.async {
        guard let self,let gesture,self.active===gesture,gesture.release==nil else {return}
        if let item,NSWorkspace.shared.frontmostApplication?.processIdentifier==selected.owner {
          gesture.landing=item
          self.landing?(true,gesture.epoch,gesture.id,nil)
          self.measured?(1,Double(attempt),0)
        } else {
          self.measured?(0,Double(attempt),0)
          let pause=[0.045,0.14,0.30,0.65]
          guard attempt<pause.count else {return}
          DispatchQueue.main.asyncAfter(deadline:.now()+pause[attempt]) { [weak self,weak gesture] in
            if let gesture {self?.pin(gesture,attempt:attempt+1)}
          }
        }
      }
    }
  }

  // Only our own echo of a real button-up can finish a confirmed drag.
  func released(at point:CGPoint) {
    guard let g=active,let end=g.release,g.landing != nil,!g.checkingRelease,
          hypot(point.x-end.point.x,point.y-end.point.y)<0.5 else {return}
    g.checkingRelease=true
    inspect(g,attempt:0)
  }

  private func inspect(_ g:Gesture, attempt:Int) {
    guard active===g,let end=g.release,let landing=g.landing,let window=g.selected else {return}
    let point=end.point
    let target=window.frame.offsetBy(dx:(point.x-g.start.x).rounded(),dy:(point.y-g.start.y).rounded())
    let screen=g.screen
    let decline={ [weak self,weak g] (reason:Int,retry:Bool) in
      DispatchQueue.main.async {
        guard let self,let g,self.active===g else {return}
        self.measured?(reason,Double(attempt),1000*(now()-end.time))
        if retry,attempt<3,now()-end.time<0.180 {
          self.inspect(g,attempt:attempt+1)
        } else {self.cancel()}
      }
    }
    // The fourth read allows Finder to finish a coalesced move. Every
    // observation rechecks the window identity and the original release.
    let delay=attempt==0 ? 0.012 : (attempt==3 ? 0.021 : 0.005)
    releaseWorker.asyncAfter(deadline:.now()+delay) { [weak self,weak g] in
      guard g != nil,now()-end.time<0.205 else {decline(4,false);return}
      let started=now()
      // Read AX first. One fresh front-to-back WindowServer snapshot then
      // verifies both the selected window number and its live geometry.
      guard let focused=landing.focusedFrame() else {decline(6,true);return}
      let ax=now()
      guard let front=Window.front(CGPoint(x:focused.midX,y:focused.minY+24)),
            front.number==window.number,front.owner==window.owner,
            front.frame.size==window.frame.size else {decline(7,false);return}
      let rect=front.frame
      let stack=now()
      func matches(_ frame:CGRect)->Bool {
        abs(frame.minX-rect.minX)<1 && abs(frame.minY-rect.minY)<1 &&
        abs(frame.width-rect.width)<1 && abs(frame.height-rect.height)<1
      }
      // The final movement may be applied between the first AX read and
      // the stack snapshot. A second read of the same pinned AX element
      // must agree with that snapshot before we may use the geometry.
      if !matches(focused) {
        guard now()-end.time<0.18, let settled=landing.focusedFrame(),matches(settled) else {
          decline(8,true);return
        }
      }
      let dx=target.minX-rect.minX,dy=target.minY-rect.minY
      // Keep native tiling, small alignments and OS edge constraints.
      guard abs(dx)<screen.width*0.22,abs(dy)<screen.height*0.22,
            DragBounds.visible(rect,in:screen),DragBounds.visible(target,in:screen),
            target.minY>=screen.minY+24,screen.insetBy(dx:24,dy:24).contains(point) else {
        decline(5,false);return
      }
      // One more read can be needed if the last real move and button-up
      // arrived together. Never retry a write, or target a replacement window.
      guard max(abs(dx),abs(dy))>1 else {decline(9,false);return}
      guard let cursor=CGEvent(source:nil)?.location,
            !CGEventSource.buttonState(.combinedSessionState,button:.left) else {decline(10,false);return}
      let observed=now()
      DispatchQueue.main.async {
        guard let self,let g,self.active===g else {return}
        let main=now()
        self.measured?(21,(started-end.time)*1000,(ax-started)*1000)
        self.measured?(22,(stack-ax)*1000,(observed-stack)*1000)
        self.measured?(23,(main-observed)*1000,(main-end.time)*1000)
        guard now()-end.time<0.22, CGDisplayBounds(CGMainDisplayID())==screen,
              hypot(cursor.x-point.x,cursor.y-point.y)<1.5 ||
                g.hoverPoints.contains(where:{hypot(cursor.x-$0.x,cursor.y-$0.y)<1.5}),
              self.mayFinish?(g.epoch,g.hoverID ?? end.id)==true,
              self.active===g, !CGEventSource.buttonState(.combinedSessionState,button:.left),
              now()-end.time<0.22 else {
          self.measured?(11,Double(attempt),1000*(now()-end.time))
          self.cancel()
          return
        }
        let result=landing.place(target.origin)
        self.measured?(result == .success ? 2 : (result == .cannotComplete ? 14 : 3),dx,dy)
        guard result == .success || result == .cannotComplete else {self.cancel();return}
        self.active=nil
        self.observeResult(window,target:target,epoch:g.epoch,press:g.id,until:now()+0.40)
      }
    }
  }

  // The position setter can return before AppKit's animation ends.
  // Publish a host-clock fence, never a predicted delay or an input ACK.
  private func observeResult(_ window:Window,target:CGRect,epoch:UInt64,press:UInt64,until:Double) {
    worker.asyncAfter(deadline:.now()+0.035) { [weak self] in
      guard let self else {return}
      let frame=window.moved(),stamp=now()
      let aligned=frame.map {abs($0.minX-target.minX)<=1 && abs($0.minY-target.minY)<=1} ?? false
      if !aligned,frame != nil,stamp<until {
        self.observeResult(window,target:target,epoch:epoch,press:press,until:until)
      } else {
        DispatchQueue.main.async {
          self.measured?(aligned ? 12:13,0,0)
          self.landing?(aligned,epoch,press,aligned ? stamp : nil)
        }
      }
    }
  }
}
