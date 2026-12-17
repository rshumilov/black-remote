import Foundation

// Only accepted, posted input contributes an estimate. None of the event
// payloads (notably text and keycodes) is retained. All times below are on
// the source display clock, including retimed or superseded submissions.
struct SourceChange {
  private struct Cue {
    var time:Double
    var kind:RegionFocus.Kind
    var cursor:CGPoint?
    var press:UInt64
    var start:CGPoint?
  }
  private var cues=[Cue]()
  private var grip:(id:UInt64,point:CGPoint)?
  private var bounds:(press:UInt64,frame:CGRect,confirmed:Double)?
  private var screen:CGRect {CGRect(x:0,y:0,width:1,height:1)}

  mutating func clear() {
    cues.removeAll(keepingCapacity:true)
    grip=nil
    bounds=nil
  }

  mutating func posted(_ s:Stroke,id:UInt64,at t:Double) {
    guard t.isFinite,id>0 else {return}
    let point=CGPoint(x:s.x,y:s.y)
    var cue=Cue(time:t,kind:.idle,cursor:nil,press:0,start:nil)
    switch s.action {
    case .release:
      clear()
      return
    case .keyDown:
      // A keyboard shortcut can minimize or restore the foreground window.
      // Retire the previous pointer cue. Do not retain the key or its flags.
      grip=nil;bounds=nil
      cue.kind = .transition
    case .flags,.keyUp:
      if grip==nil {return}
      grip=nil;bounds=nil
    case .down:
      bounds=nil
      grip=s.button==0 && s.clicks==1 ? (id,point):nil
      cue.cursor=point
      cue.kind = .transition
    case .up:
      grip=nil
      cue.cursor=point
      cue.kind = .transition
    case .drag:
      cue.cursor=point
      if let grip,s.button==0 {
        cue.kind = .drag
        cue.press=grip.id
        cue.start=grip.point
      } else {cue.kind = .hover}
    case .scroll:
      if s.trackPhase != nil, s.dx == 0, s.dy == 0, s.pinch ?? 0 == 0 { return }
      cue.cursor=point
      cue.kind = s.pinch == nil ? .wheel : .transition
    case .move:
      cue.cursor=point
      cue.kind = .hover
    }
    if cues.count>=128 {cues.removeFirst(32)}
    cues.append(cue)
  }

  mutating func confirmed(_ box:DragBounds,press:UInt64,at t:Double) {
    guard box.valid,let grip,grip.id==press else {return}
    bounds=(press,box.rect(screen.size),t)
  }
  mutating func invalidate(_ press:UInt64) {
    if grip?.id==press {grip=nil}
    if bounds?.press==press {bounds=nil}
  }

  func recentMotion(at t:Double)->Bool {
    guard let last=cues.last,t>=last.time,t-last.time<0.42 else {return false}
    return last.kind == .drag || last.kind == .hover || last.kind == .wheel
  }

  func focus(at t:Double,damage:[CGRect],constrained:Bool)->RegionFocus {
    guard let cue=cues.last(where:{$0.time<=t}) else {
      return RegionFocus(damage:damage,constrained:constrained)
    }
    let age=t-cue.time
    var kind=cue.kind
    var rect:CGRect?
    var press:UInt64=0
    switch kind {
    case .drag:
      if let b=bounds,b.press==cue.press,b.confirmed<=t,
         let start=cue.start,let cursor=cue.cursor,age<0.35 {
        let r=b.frame.offsetBy(dx:cursor.x-start.x,dy:cursor.y-start.y)
        if !r.intersection(screen).isEmpty {press=b.press;rect=r}
      }
      if rect==nil {kind = age<0.18 ? .hover : .idle}
    case .hover: if age>0.22 {kind = .idle}
    case .wheel: if age>0.32 {kind = .idle}
    case .transition:
      // Moving a window, closing a popover and minimizing can all start
      // at the same point. Use the whole picture for a broad repaint.
      let area=damage.reduce(CGFloat(0)) {$0+$1.width*$1.height}
      if age>0.5 {kind = .idle}
      else if area<0.14 {kind = cue.cursor == nil ? .idle : .hover}
    case .idle: break
    }
    return RegionFocus(kind:kind,cursor:kind == .idle ? nil:cue.cursor,press:press,
                       window:rect,damage:damage,constrained:constrained)
  }
}

// Cumulative counters share the lifetime of RegionSender.Comparisons.
// Only aggregate classifications are written to the stream statistics.
struct ChangeTotals {
  private static let names=["idle","hover","drag","wheel","transition"]
  private var offered=Array(repeating:0,count:names.count)
  private var chosen=Array(repeating:0,count:names.count)
  private var total=0,damaged=0,constrained=0,backup=0,acceptedSlow=0,acceptedBackup=0
  private var sampled=0,sharp=0,broad=0,boosted=0,retired=0,sampleMicros=0
  mutating func boost() {boosted+=1}
  mutating func sample(_ scan:ScreenDetail.Sample,cost:Double) {
    sampled+=1;sampleMicros+=Int(min(1,max(0,cost))*1e6)
    if scan.newType {sharp+=1}
    if scan.broad {broad+=1}
  }
  mutating func superseded() {retired+=1}
  private var advancedSlots=0,advanceMicros=0
  private var deferred=0,resumedWithInput=0,heldMicros=0
  static let columns=names.map{",focus_"+$0}.joined()+names.map{",applied_"+$0}.joined()
    + ",focus_submits,focus_damage,focus_constrained,focus_tls,applied_constrained,applied_tls"
    + ",area_advanced,area_advance_us,credit_held,credit_new_input,credit_hold_us"
    + ",detail_scans,detail_strokes,detail_broad,detail_budget,detail_omitted,detail_us"
  mutating func resumed(after seconds:Double,newInput:Bool) {
    deferred+=1
    if newInput {resumedWithInput+=1}
    heldMicros+=Int(min(1,max(0,seconds))*1e6)
  }
  mutating func advanced(_ lead:Double) {
    advancedSlots+=1
    advanceMicros+=Int(max(0,lead)*1e6)
  }
  mutating func submit(_ cue:RegionFocus,eligible:Bool,udp:Bool) {
    total+=1
    guard eligible else {return}
    offered[cue.kind.rawValue]+=1
    if !cue.damage.isEmpty {damaged+=1}
    if cue.constrained {constrained+=1}
    if !udp {backup+=1}
  }
  mutating func sent(_ cue:RegionFocus,udp:Bool) {
    chosen[cue.kind.rawValue]+=1
    if cue.constrained {acceptedSlow+=1}
    if !udp {acceptedBackup+=1}
  }
  var row:String {
    (offered+chosen+[total,damaged,constrained,backup,acceptedSlow,acceptedBackup,advancedSlots,advanceMicros,
                     deferred,resumedWithInput,heldMicros,sampled,sharp,broad,boosted,retired,sampleMicros])
      .map{",\($0)"}.joined()
  }
}
