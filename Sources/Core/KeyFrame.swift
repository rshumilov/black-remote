import Foundation

/// Exactly one keyboard event inside the existing authenticated control record.
/// A keyboard record must carry a recognized layout or no layout.
/// Nothing here changes expiry, ownership, queue order or the release path.
enum CompactKey {
  static let maximum = 90
  private static let layouts = ["ABC", "US", "Russian", "RussianWin", "Russian-Phonetic",
    "Ukrainian", "Ukrainian-PC", "Ukrainian-QWERTY"].map { "com.apple.keylayout." + $0 }

  private static func number(_ x: UInt64, into d: inout Data) {
    var value=x
    while value>=128 {
      d.append(UInt8(value & 127) | 128)
      value >>= 7
    }
    d.append(UInt8(value))
  }

  private static func number(_ data: Data, _ i: inout Int) -> UInt64? {
    var value:UInt64=0
    for part in 0..<10 {
      guard i<data.endIndex else {return nil}
      let octet=data[i]
      i+=1
      guard part<9 || octet<=1 else {return nil}
      value |= UInt64(octet & 127) << (part*7)
      if octet<128 {return part==0 || octet != 0 ? value : nil}
    }
    return nil
  }

  private static func tri(_ value: Bool?) -> UInt8 {
    guard let value else {return 0}
    return value ? 2 : 1
  }
  private static func flag(_ value: UInt8) -> Bool? {
    value == 0 ? nil : value == 2
  }

  static func encode(_ m:Control) -> Data? {
    guard m.kind == .input, m.stamp.isFinite, m.stamp>0, m.id>0, m.epoch>0,
          let s=m.stroke, s.valid, s.x==0, s.y==0, s.dx==0, s.dy==0, s.button==0, s.clicks==1,
          m.visible==nil, m.screen==nil, m.phase==nil, m.ticket==nil,
          m.depth==nil, m.version==nil, m.echo==nil, m.applied==nil
    else {return nil}
    let action:UInt8
    switch s.action {
    case .keyDown: action=0xb0
    case .keyUp: action=0xb1
    case .flags: action=0xb2
    default:return nil
    }
    var layout:UInt8=0
    if let name=m.layout {
      guard let index=layouts.firstIndex(of:name) else {return nil}
      layout=UInt8(index+1)
    }
    var data=Data(capacity:32)
    data.append(action)
    data.append(UInt8(s.key))
    data.append(tri(s.repeated) | (tri(s.modifierDown)<<2) | (s.text==nil ? 0 : 16))
    data.append(layout)
    data.put(m.stamp.bitPattern)
    number(m.epoch,into:&data)
    number(m.id,into:&data)
    number(s.flags,into:&data)
    if let text=s.text {data.append(contentsOf:text.utf8)}
    return data.count<=maximum ? data : nil
  }

  static func decode(_ d:Data) -> Control? {
    guard d.count>=15, d.count<=maximum else {return nil}
    let a=d.startIndex
    let action:Action
    switch d[a] {
    case 0xb0:action = .keyDown
    case 0xb1:action = .keyUp
    case 0xb2:action = .flags
    default:return nil
    }
    let key=UInt16(d[a+1]), meta=d[a+2], which=Int(d[a+3])
    let rep=meta&3, modifier=(meta>>2)&3
    guard meta & 0xe0 == 0, rep<3,modifier<3,key<128,which<=layouts.count else {return nil}
    let stamp=Double(bitPattern:d.number(4) as UInt64)
    var i=a+12
    guard stamp.isFinite,stamp>0,
          let epoch=number(d,&i),epoch>0,let id=number(d,&i),id>0,
          let flags=number(d,&i) else {return nil}
    var s=Stroke(action:action,key:key,flags:flags)
    s.repeated=flag(rep)
    s.modifierDown=flag(modifier)
    if meta&16 != 0 {
      guard d.endIndex-i<=48, let text=String(validating:d[i...],as:UTF8.self) else {return nil}
      s.text=text
    } else if i != d.endIndex {return nil}
    guard s.valid else {return nil}
    return Control(.input,epoch:epoch,id:id,stamp:stamp,stroke:s,
                   layout:which>0 ? layouts[which-1] : nil)
  }
}

// Every move and drag carries exact IEEE coordinates,
// time, ownership and button/modifier state. No relative or predicted motion.
enum CompactMotion {
  static let size = 51
  static func encode(_ m: Control) -> Data? {
    guard m.kind == .input, let s = m.stroke, s.action == .move || s.action == .drag,
          s.valid, s.key == 0, s.text == nil, s.dx == 0, s.dy == 0, s.modifierDown == nil,
          s.repeated == nil, m.id > 0, m.epoch > 0, m.stamp.isFinite, m.stamp > 0,
          m.ticket == nil, m.layout == nil, m.screen == nil, m.visible == nil,
          m.phase == nil, m.version == nil, m.depth == nil, m.applied == nil,
          m.echo == nil else { return nil }
    var d = Data(capacity: size)
    d.append(s.action == .move ? 0xc0 : 0xc1)
    d.append(UInt8(s.button))
    d.append(UInt8(s.clicks))
    d.put(m.epoch)
    d.put(m.id)
    d.put(m.stamp.bitPattern)
    d.put(s.x.bitPattern)
    d.put(s.y.bitPattern)
    d.put(s.flags)
    return d
  }
  static func decode(_ d: Data) -> Control? {
    guard d.count == size, let code = d.first, code == 0xc0 || code == 0xc1 else { return nil }
    let start = d.startIndex
    let epoch: UInt64 = d.number(3), id: UInt64 = d.number(11)
    let stamp = Double(bitPattern: d.number(19))
    let s = Stroke(action: code == 0xc0 ? .move : .drag,
      x: Double(bitPattern: d.number(27)), y: Double(bitPattern: d.number(35)),
      flags: d.number(43), button: Int(d[start + 1]), clicks: Int(d[start + 2]))
    guard epoch > 0, id > 0, stamp.isFinite, stamp > 0, s.valid else { return nil }
    return Control(.input, epoch: epoch, id: id, stamp: stamp, stroke: s)
  }
  static func adjacent(_ a: Control, _ b: Control) -> Bool {
    guard a.kind == .input, b.kind == .input, a.epoch == b.epoch, a.id < b.id,
          let x = a.stroke, let y = b.stroke else { return false }
    return (x.action == .move || x.action == .drag) && x.action == y.action
      && x.flags == y.flags && x.button == y.button && x.clicks == y.clicks
  }
}
