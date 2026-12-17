import Foundation
import Network
import Security

struct Route {
  let host: String, viewer: String
  let port: NWEndpoint.Port
  static let production: Route = {
    let info = Bundle.main.infoDictionary
    // Command-line checks use documentation addresses. Installed applications
    // always get validated private addresses from build.sh.
    let black = info?["BRBlackAddress"] as? String ?? "192.0.2.10"
    let white = info?["BRWhiteAddress"] as? String ?? "192.0.2.20"
    return Route(host: black, viewer: white, port: 48127)
  }()
  private static let reversed = Route(host: production.viewer, viewer: production.host, port: production.port)
  #if BR_LOCAL_BLACK || !BR_DUPLEX
    static let localName = "Black", peerName = "White"
    static let incoming = production
    static let outgoing = reversed
  #else
    static let localName = "White", peerName = "Black"
    static let incoming = reversed
    static let outgoing = production
  #endif
  static let test = Route(host: "127.0.0.1", viewer: "127.0.0.1", port: 48128)
  func accepts(_ endpoint: NWEndpoint) -> Bool {
    guard case .hostPort(let address, _) = endpoint, case .ipv4(let ip) = address else {
      return false
    }
    return ip.rawValue == IPv4Address(viewer)?.rawValue
  }
}
enum Pair {
  static func random() -> Data {
    var g = SystemRandomNumberGenerator()
    return Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &g) })
  }
  private static var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Bundle.main.bundleIdentifier ?? "local.blackremote.lab",
      kSecAttrAccount as String: "peer-v1",
    ]
  }
  static func load() -> Data? { try? current() }
  static func current() throws -> Data? {
      return try fromKeychain()
  }
  private static func fromKeychain() throws -> Data? {
    var q = query
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let d = result as? Data, d.count == 32 else {
      throw CocoaError(.fileReadNoPermission)
    }
    return d
  }
  static func save(_ d: Data, replace: Bool = true) -> Bool {
    guard d.count == 32 else { return false }
    var q = query
    q[kSecValueData as String] = d
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let s = SecItemAdd(q as CFDictionary, nil)
    if replace && s == errSecDuplicateItem {
      return SecItemUpdate(query as CFDictionary, [kSecValueData as String: d] as CFDictionary)
        == errSecSuccess
    }
    return s == errSecSuccess
  }
  @discardableResult static func forget() -> Bool {
    let status=SecItemDelete(query as CFDictionary)
    guard status==errSecSuccess || status==errSecItemNotFound else {return false}
    return true
  }
  static func options(_ key: Data, video: Bool = false) -> NWParameters {
    precondition(key.count == 32)
    let tls = NWProtocolTLS.Options()
    let tcp = NWProtocolTCP.Options()
    let o = tls.securityProtocolOptions
    // TLS_PSK_WITH_AES_128_GCM_SHA256. No PKI or trust-all fallback.
    sec_protocol_options_append_tls_ciphersuite(o, tls_ciphersuite_t(rawValue: 0x00A8)!)
    let psk = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let name = Data("blackremote-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(o, psk as __DispatchData, name as __DispatchData)
    sec_protocol_options_set_min_tls_protocol_version(o, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(o, .TLSv12)
    sec_protocol_options_set_verify_block(o, { _, _, done in done(false) }, .main)
    tcp.noDelay = true
    tcp.connectionTimeout = 4
    tcp.disableAckStretching = true
    let parameters = NWParameters(tls: tls, tcp: tcp)
    parameters.serviceClass = video ? .interactiveVideo : .responsiveData
    return parameters
  }
}

extension Data {
  mutating func put<T: FixedWidthInteger>(_ n: T) {
    var x = n.bigEndian
    Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
  }
  func number<T: FixedWidthInteger>(_ i: Int) -> T {
    withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: i, as: T.self)) }
  }
}
// Preserve control message boundaries inside writes. A burst cannot fill the
// transport callback window with individual key events. This queue is never
// shared by two sockets, and is discarded on loss of authority.
struct ControlBacklog {
  struct Entry {
    let message: Control
    let queued: Double
  }
  private var buffer = [Entry]()
  static let maximum = 2048
  var count: Int { buffer.count }
  mutating func discardInput() {
    buffer.removeAll { $0.message.kind == .input || $0.message.kind == .wake }
  }
  mutating func append(_ m: Control, at t: Double) -> Bool {
    if (m.kind == .input && m.stroke?.action == .release) || m.kind == .leave {
      discardInput()
    }
    if let previous = buffer.last?.message, CompactMotion.adjacent(previous, m) {
      buffer.removeLast()
    }
    guard count < Self.maximum else { return false }
    buffer.append(Entry(message:m, queued:t))
    return true
  }
  mutating func take(_ limit: Int, at t: Double) -> [Control] {
    if let stale = buffer.first(where: {
      ($0.message.kind == .input || $0.message.kind == .wake) && t - $0.queued >= 0.35
    }) {
      // Never play the tail of an expired shortcut. A release is idempotent
      // and can only affect the same ownership epoch.
      discardInput()
      let release = Control(.input,epoch:stale.message.epoch,stroke:Stroke(action:.release))
      buffer.insert(Entry(message:release,queued:t),at:0)
    }
    let n = min(count, limit)
    let group = buffer.prefix(n).map { $0.message }
    buffer.removeFirst(n)
    return group
  }
}

final class PipeLink {
  let net: NWConnection
  var ready: (() -> Void)?, packet: ((Data) -> Void)?, lost: (() -> Void)?
  var writable: (() -> Void)?
  var limit = 4096, last = now(), pending = 0
  private(set) var closed = false
  private var backlog = ControlBacklog()
  private let encoder = JSONEncoder(), decoder = JSONDecoder()
  private var incoming = Data()
  private(set) var pendingBytes = 0
  private(set) var peakBacklog = 0
  // Sample sender-side residence only. NWConnection contentProcessed
  // does not assert that the remote endpoint received anything.
  final class EchoTimes {
    var groups=0, wait=0.0, local=0.0, verified=0, rejected=0
    func take() -> String {
      defer {groups=0;wait=0;local=0;verified=0;rejected=0}
      return String(format:",%d,%.3f,%.3f,%d,%d",groups,wait*1000,local*1000,verified,rejected)
    }
  }
  var echoTimes:EchoTimes?
  init(_ net: NWConnection) { self.net = net }
  convenience init(_ route: Route, _ key: Data, video: Bool = false) {
    let p = Pair.options(key, video: video)
    p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(route.viewer), port: .any)
    self.init(NWConnection(host: NWEndpoint.Host(route.host), port: route.port, using: p))
  }
  private(set) var authenticationRejected = false
  private var negotiated = false
  // Enabled only by the host after validating the authenticated control hello.
  var acceptsInput = false
  private var deferredPoint: Control?
  private var deliverPoint: ((Control) -> Void)?
  private var previousPoint: Control?
  private var sentPointAt = -Double.infinity
  private var waitPoint: DispatchWorkItem?
  private func flushPoint(boundary: Bool = true) {
    if boundary {
      previousPoint = nil
      sentPointAt = -.infinity
    }
    guard let point = deferredPoint else { return }
    let t = now()
    // TCP can deliver an 80 ms run of moves in many callbacks at once.
    // Post the first sample immediately, then merge only the tail within
    // a single 240 Hz interval. All button and modifier barriers flush it.
    if !boundary, let previousPoint, CompactMotion.adjacent(previousPoint, point),
       t - sentPointAt < 1.0/240 {
      if waitPoint == nil {
        let work = DispatchWorkItem { [weak self] in
          self?.waitPoint = nil
          self?.flushPoint(boundary: false)
        }
        waitPoint = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (1.0/240 - (t-sentPointAt)), execute: work)
      }
      return
    }
    waitPoint?.cancel()
    waitPoint = nil
    deferredPoint = nil
    if !boundary { previousPoint = point; sentPointAt = t }
    if !closed { deliverPoint?(point) }
  }
  func start() {
    net.stateUpdateHandler = { [weak self] state in
      guard let self, !self.closed else { return }
      switch state {
      case .ready:
        self.last = now()
        self.negotiated = true
        self.ready?()
        self.header()
      case .failed(let error), .waiting(let error):
        if !self.negotiated, case .tls(let status) = error,
           status == errSSLPeerBadRecordMac || status == errSSLBadRecordMac {
          self.authenticationRejected = true
        }
        self.close()
      case .cancelled: self.close()
      default: break
      }
    }
    net.viabilityUpdateHandler = { [weak self] ok in if !ok { self?.close() } }
    net.start(queue: .main)
  }
  func close(source: Int = #line) {
    if closed { return }
    SoundTrace.note(45,source,limit == 4096 ? 1 : 2)
    closed = true
    backlog = ControlBacklog()
    deferredPoint = nil
    deliverPoint = nil
    incoming = Data()
    writable = nil
    net.forceCancel()
    let end = lost
    lost = nil
    ready = nil
    packet = nil
    end?()
  }
  // Sever all app callbacks immediately. An explicit leave must reach the
  // peer before either channel is reset, particularly in a hidden Space.
  // This final record cannot carry a stroke or extend a connection's rights.
  func finish(_ kind: Control.Kind, epoch: UInt64, visibility: UInt64,
              video: PipeLink?, phase: Phase? = nil) {
    lost = nil
    video?.lost = nil
    video?.packet = nil
    video?.writable = nil
    guard negotiated, !closed, kind == .leave || kind == .state && phase == .denied,
          let bytes = try? encoder.encode(Control(kind, epoch: epoch, id: visibility, phase: phase))
    else { close(); video?.close(); return }
    closed = true
    ready = nil
    packet = nil
    deliverPoint = nil
    deferredPoint = nil
    incoming = Data()
    backlog = ControlBacklog()
    var record = Data(capacity: bytes.count + 4)
    record.put(UInt32(bytes.count))
    record.append(bytes)
    let transport = net
    transport.send(content: record, contentContext: .finalMessage, isComplete: true,
      completion: .contentProcessed { error in
        transport.cancel()
        if error != nil { video?.close() }
      })
    // Already dispatched video callbacks are detached from the retired client.
    // Bound cleanup independently of TCP and of a possible absent peer.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
      transport.forceCancel()
      video?.close()
    }
  }
  private func receiveControls() {
    // Read multiple small frames per Network.framework callback. The prefix
    // is checked before accepting any body, including a fragmented prefix.
    net.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, eof, err in
      guard let self, !self.closed else { return }
      guard let data, !data.isEmpty else { self.close(); return }
      self.incoming.append(data)
      var offset = 0
      while !self.closed && self.incoming.count - offset >= 4 {
        let n = Int(self.incoming.number(offset) as UInt32)
        guard n > 0, n <= self.limit else { self.close(); return }
        guard self.incoming.count - offset >= n + 4 else { break }
        let begin = self.incoming.startIndex + offset + 4
        let body = self.incoming.subdata(in: begin..<(begin+n))
        offset += n + 4
        self.last = now()
        self.packet?(body)
      }
      self.flushPoint(boundary: false)
      guard !self.closed else { return }
      if offset > 0 { self.incoming.removeFirst(offset) }
      if err != nil || eof { self.close() } else { self.receiveControls() }
    }
  }
  private var gated=false, resumeHeader=false
  // Only the picture link can wait for decoder slots. Never hold up input,
  // visibility, release, control heartbeats or ownership changes behind it.
  func gateFrames(_ hold:Bool) {
    guard !closed,limit>4096 else {return}
    gated=hold
    if !hold && resumeHeader {resumeHeader=false;header()}
  }
  private func header() {
    guard !closed else { return }
    if limit <= 4096 { receiveControls(); return }
    if gated {resumeHeader=true;return}
    net.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] d, _, _, _ in
      guard let self, !self.closed else { return }
      guard let d, d.count == 4 else {
        self.close()
        return
      }
      let n = Int(d.number(0) as UInt32)
      guard n > 0, n <= self.limit else {
        self.close()
        return
      }
      self.net.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] d, _, _, _ in
        guard let self, !self.closed else { return }
        guard let d, d.count == n else {
          self.close()
          return
        }
        self.last = now()
        self.packet?(d)
        self.header()
      }
    }
  }
  func cancelInput() { backlog.discardInput() }
  // During UDP fallback keep input first. Live sound may be dropped,
  // never queued behind an accumulating send backlog.
  func sendSound(_ data:Data,epoch:UInt64)->Bool {
    guard !closed,epoch != 0,pending<2,pendingBytes<1900,backlog.count==0,
          !data.isEmpty,data.count<=1536 else{return false}
    var message=Control(.sound,epoch:epoch)
    message.soundPayload=data
    send(message)
    return !closed
  }
  func send(_ m: Control) {
    guard !closed else { return }
    guard backlog.append(m,at:now()) else { close();return }
    peakBacklog = max(peakBacklog,backlog.count)
    flush(urgent: m.kind == .leave || m.kind == .visibility || m.stroke?.action == .release)
  }
  private func flush(urgent: Bool = false) {
    guard !closed, backlog.count > 0, pending < (urgent ? 8 : 4) else { return }
    let group = backlog.take(64, at:now())
    var payload = Data(capacity: group.count * 180)
    for m in group {
      let record: Data?
      switch m.kind == .input ? m.stroke?.action : nil {
      case .move, .drag: record = CompactMotion.encode(m)
      case .keyDown, .keyUp, .flags: record = CompactKey.encode(m)
      default: record = try? encoder.encode(m)
      }
      guard let bytes = record, !bytes.isEmpty, bytes.count <= 4096 else {
        close(); return
      }
      payload.put(UInt32(bytes.count))
      payload.append(bytes)
    }
    let echo = echoTimes == nil ? nil : group.first(where:{$0.kind == .pong})?.stamp
    write(payload,echo:echo)
  }
  func sendData(_ d: Data) {
    guard !closed else { return }
    guard pending < 64 && d.count <= 12 * 1024 * 1024 else {
      close()
      return
    }
    var payload = Data(capacity: d.count + 4)
    payload.put(UInt32(d.count))
    payload.append(d)
    write(payload)
  }
  private func write(_ payload: Data, echo:Double?=nil) {
    let size = payload.count
    let submitted = echo == nil ? 0 : now()
    if let echo,let m=echoTimes {
      m.groups+=1
      m.wait=max(m.wait,submitted-echo)
    }
    pending += 1
    pendingBytes += size
    net.send(
      content: payload,
      completion: .contentProcessed { [weak self] error in
        guard let self else { return }
        self.pending -= 1
        self.pendingBytes -= size
        if submitted>0,let m=self.echoTimes {m.local=max(m.local,now()-submitted)}
        guard error == nil else { self.close(); return }
        self.flush()
        if !self.closed && self.pending < 2 { self.writable?() }
      })
  }
  func messages(_ f: @escaping (Control) -> Void) {
    deliverPoint = f
    packet = { [weak self] d in
      guard let link = self, !link.closed else { return }
      if let byte = d.first, byte == 0xc0 || byte == 0xc1 {
        guard link.acceptsInput, let point = CompactMotion.decode(d) else {
          link.close()
          return
        }
        if let previous = link.deferredPoint, !CompactMotion.adjacent(previous, point) {
          link.flushPoint()
        }
        if !link.closed { link.deferredPoint = point }
        return
      }
      if let byte=d.first,byte>=128 {
        link.flushPoint()
        guard !link.closed else { return }
        guard link.acceptsInput,let decoded=CompactKey.decode(d) else {
          self?.close()
          return
        }
        f(decoded)
        return
      }
      guard let m = try? self?.decoder.decode(Control.self, from: d) else {
        self?.close()
        return
      }
      if m.kind == .input {
        guard link.acceptsInput, let action = m.stroke?.action,
              [.down, .up, .scroll, .release].contains(action) else { link.close(); return }
      }
      // A delivery credit does not change input order or ownership.
      // First-frame ACKs, state, release and discrete input are barriers.
      if m.kind != .ack || m.phase != nil { link.flushPoint() }
      guard !link.closed else { return }
      f(m)
    }
  }
}
final class Hub {
  let route: Route, listener: NWListener
  var waiting = [ObjectIdentifier: PipeLink]()
  var onJoin: ((PipeLink, Control) -> Void)?, onReady: (() -> Void)?, onFail: (() -> Void)?
  init(_ route: Route, _ key: Data) throws {
    self.route = route
    // The listening side shares one port. Its payload is predominantly video.
    // White opens the low-volume input side as responsive data separately.
    let p = Pair.options(key, video: true)
    p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(route.host), port: route.port)
    listener = try NWListener(using: p)
  }
  func start() {
    listener.stateUpdateHandler = { [weak self] s in
      switch s {
      case .ready: self?.onReady?()
      case .failed, .waiting: self?.onFail?()
      default: break
      }
    }
    listener.newConnectionHandler = { [weak self] c in
      guard let self, self.onJoin != nil, self.route.accepts(c.endpoint), self.waiting.count < 6 else {
        c.cancel()
        return
      }
      let l = PipeLink(c)
      let id = ObjectIdentifier(l)
      self.waiting[id] = l
      l.lost = { [weak self] in self?.waiting[id] = nil }
      l.messages { [weak self, weak l] m in
        guard let self, let l else { return }
        self.waiting[id] = nil
        guard let join = self.onJoin else { l.close(); return }
        join(l, m)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak l] in
        guard let l, self?.waiting[id] === l else { return }
        l.close()
      }
      l.start()
    }
    listener.start(queue: .main)
  }
  func stop() {
    onJoin = nil
    onReady = nil
    onFail = nil
    listener.cancel()
    for l in Array(waiting.values) { l.close() }
    waiting.removeAll()
  }
  deinit { stop() }
}
