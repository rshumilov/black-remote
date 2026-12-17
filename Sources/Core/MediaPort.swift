import Darwin
import Foundation

// Opt-in measurement of the client's own authenticated video, including
// assembled frames the renderer later skips. No payload or address is logged.
// The kernel timestamp belongs to our UDP socket, after the tunnel.
private final class MediaArrivalLog {
  struct Sample {
    let epoch:UInt64,id:UInt64,first:Double,firstRead:Double
    var last=0.0,lastRead=0.0,ready=0.0,gap=0.0,wait=0.0
    var parts=0,bytes=0,fixed=0
    var firstSeq:UInt64=0,lastSeq:UInt64=0
  }
  private final class Output {
    let file:FileHandle
    let queue=DispatchQueue(label:"BlackRemote.media.timings",qos:.utility)
    var frames=0
    init?() {
      let url=FileManager.default.temporaryDirectory.appendingPathComponent("BlackRemote-\(getpid())-ingress.csv")
      let fd=open(url.path,O_WRONLY|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_EXCL,0o600)
      guard fd>=0 else{return nil}
      file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
      let names="epoch,id,first,last,firstRead,lastRead,ready,main,gap,wait,parts,bytes,fixed,firstSeq,lastSeq\n"
      do {try file.write(contentsOf:Data(names.utf8))} catch {return nil}
    }
    func append(_ a:Sample,_ main:Double) {
      queue.async { [self] in
        guard frames<864_000 else{return}
        frames+=1
        let row="\(a.epoch),\(a.id),\(a.first),\(a.last),\(a.firstRead),\(a.lastRead),\(a.ready),\(main),"
          + "\(a.gap),\(a.wait),\(a.parts),\(a.bytes),\(a.fixed),\(a.firstSeq),\(a.lastSeq)\n"
        try? file.write(contentsOf:Data(row.utf8))
      }
    }
  }
  private static let log=Output()
  private let output:Output
  private let seconds:Double
  private var stamps=[UInt64](repeating:0,count:16)
  private var assembling=[UInt64:Sample]()
  private var kernel=0.0,taken=0.0,previous=0.0
  init?(_ descriptor:Int32) {
    guard let out=Self.log else{return nil}
    var flag:Int32=1,scale=mach_timebase_info_data_t()
    guard mach_timebase_info(&scale)==KERN_SUCCESS,scale.denom>0,
      setsockopt(descriptor,SOL_SOCKET,SO_TIMESTAMP_MONOTONIC,&flag,socklen_t(MemoryLayout<Int32>.size))==0 else{return nil}
    seconds=Double(scale.numer)/Double(scale.denom)*1.0e-9
    output=out
    assembling.reserveCapacity(32)
  }
  func read(_ fd:Int32,_ p:UnsafeMutableRawBufferPointer)->Int {
    var v=iovec(iov_base:p.baseAddress,iov_len:p.count)
    var ticks:UInt64=0
    let n=stamps.withUnsafeMutableBytes { (buffer:UnsafeMutableRawBufferPointer)->Int in
      withUnsafeMutablePointer(to:&v) { vector in
        var h=msghdr()
        h.msg_iov=vector
        h.msg_iovlen=1
        h.msg_control=buffer.baseAddress
        h.msg_controllen=socklen_t(buffer.count)
        let size=recvmsg(fd,&h,0)
        guard size>0 else{return size}
        guard h.msg_flags & MSG_TRUNC == 0 else{return p.count}
        let length=min(buffer.count,Int(h.msg_controllen))
        // Darwin aligns ancillary fields to 32 bits, including on arm64.
        let start=(MemoryLayout<cmsghdr>.size+3) & ~3
        var off=0
        while off+start<=length {
          let c=buffer.loadUnaligned(fromByteOffset:off,as:cmsghdr.self)
          let count=Int(c.cmsg_len)
          guard count>=start,count<=length-off else{break}
          if c.cmsg_level==SOL_SOCKET,c.cmsg_type==SCM_TIMESTAMP_MONOTONIC,count>=start+8 {
            ticks=buffer.loadUnaligned(fromByteOffset:off+start,as:UInt64.self)
            break
          }
          off+=(count+3) & ~3
        }
        return size
      }
    }
    if n>0 {kernel=Double(ticks)*seconds;taken=now()}
    return n
  }
  func packet(_ e:UInt64,_ id:UInt64,_ sequence:UInt64) {
    let dt=(kernel>=previous && previous>0) ? kernel-previous:0
    if kernel>0 {previous=kernel}
    if assembling[id]?.epoch != e {
      if assembling.count>=32,let first=assembling.keys.min(){assembling.removeValue(forKey:first)}
      assembling[id]=Sample(epoch:e,id:id,first:kernel,firstRead:taken,firstSeq:sequence)
    }
    guard var a=assembling[id] else{return}
    a.gap=max(a.gap,dt)
    if kernel>0 {a.wait=max(a.wait,taken-kernel)}
    a.parts+=1
    a.last=kernel;a.lastRead=taken;a.lastSeq=sequence
    assembling[id]=a
  }
  func assembled(_ epoch:UInt64,_ id:UInt64,_ bytes:Int,_ fixed:Int)->Sample? {
    guard var s=assembling.removeValue(forKey:id),s.epoch==epoch else{return nil}
    s.ready=now();s.bytes=bytes;s.fixed=fixed
    return s
  }
  func delivered(_ s:Sample) {output.append(s,now())}
}

// A media socket is scoped to the two IPv4 addresses already used by TLS.
// It never listens on INADDR_ANY and never learns a destination from UDP.
final class MediaPort {
  let port: UInt16
  private let descriptor: Int32, host: Bool, peer: String
  private var reader: DispatchSourceRead?
  private let io = DispatchQueue(label: "remote.media", qos: .userInteractive)
  private let gate = NSLock()
  private var active: UInt64 = 0, closed = false
  private var cipher: MediaCipher?
  private var assembler = MediaAssembler()
  private var buffers = [UInt8](repeating: 0, count: MediaPacket.mtu + 1)
  private let ingress: MediaArrivalLog?
  private var failureAt = 0.0
  struct Counts {
    var sent = 0, sentBytes = 0, discarded = 0, sendErrors = 0
    var valid = 0, receivedBytes = 0, reordered = 0, highest: UInt64 = 0
    var missing: Int { max(0,Int(highest)-valid) }
  }
  private var counters = Counts()
  var stats: Counts {
    gate.lock()
    defer { gate.unlock() }
    return counters
  }
  private struct Batch {
    let packets: [Data], epoch: UInt64, maySkip: Bool, burst: Int, spacing: Double
    var offset = 0, began = 0.0
  }
  private var batches = [Batch]()
  private var pump: DispatchWorkItem?
  private var serial: UInt64 = 0
  var proved: ((UInt64) -> Void)?
  var failed: (() -> Void)?
  var received: ((Data, UInt64, Int) -> Void)?
  var soundReceived: ((Data,UInt64) -> Void)?
  var partial: ((UInt64,[UInt16]) -> Void)?

  private static func address(_ ip: String, _ port: UInt16) -> sockaddr_in? {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return nil }
    let value = UInt32(bigEndian: addr.sin_addr.s_addr)
    guard value == 0x7f000001 || (value & 0xffc00000) == 0x64400000 else { return nil }
    return addr
  }

  init?(_ route: Route, host: Bool) {
    self.host = host
    peer = host ? route.viewer : route.host
    guard var local = Self.address(host ? route.host : route.viewer, 0) else { return nil }
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return nil }
    var keep = false
    defer { if !keep { Darwin.close(fd) } }
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { return nil }
    var buffer: Int32 = 512 * 1024
    for option in [SO_RCVBUF,SO_SNDBUF] {
      _ = setsockopt(fd, SOL_SOCKET, option, &buffer, socklen_t(MemoryLayout<Int32>.size))
    }
    var video = Int32(NET_SERVICE_TYPE_VI)
    _ = setsockopt(fd,SOL_SOCKET,SO_NET_SERVICE_TYPE,&video,socklen_t(MemoryLayout<Int32>.size))
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &local) { address in
      address.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd,$0,length) == 0 && getsockname(fd,$0,&length) == 0
      }
    }
    guard ok, UInt16(bigEndian: local.sin_port) >= 1024 else { return nil }
    ingress = !host && CommandLine.arguments.contains("--stream-statistics")
      ? MediaArrivalLog(fd) : nil
    descriptor = fd
    port = UInt16(bigEndian: local.sin_port)
    keep = true
  }

  func connect(_ remote: UInt16, ticket: String, salt: Data) -> Bool {
    guard !closed, reader == nil, var address = Self.address(peer,remote),
          let keys = MediaCipher(ticket:ticket,salt:salt,hostPort:host ? port : remote,
                                 viewerPort:host ? remote : port,host:host) else { return false }
    let fd = descriptor
    let result = withUnsafePointer(to: &address) { addr in
      addr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard result == 0 else { return false }
    cipher = keys
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
    reader = source
    source.setEventHandler { [weak self] in self?.drain() }
    source.setCancelHandler { Darwin.close(fd) }
    source.resume()
    return true
  }

  // Invalidate queued sends synchronously on lock, takeover or Space change.
  // Reset partial images, but the counter and replay window live for the key.
  func activate(_ epoch: UInt64) {
    gate.lock()
    if !closed { active = epoch }
    gate.unlock()
    io.async { [weak self] in
      self?.resetOutput()
      self?.assembler = MediaAssembler()
    }
  }
  func cancelOutput() { io.async { [weak self] in self?.resetOutput() } }
  private func resetOutput() {
    serial &+= 1
    pump?.cancel()
    pump = nil
    batches.removeAll(keepingCapacity:true)
  }
  private var epoch: UInt64 {
    gate.lock()
    defer { gate.unlock() }
    return active
  }
  func close() {
    gate.lock()
    guard !closed else { gate.unlock(); return }
    closed = true
    active = 0
    gate.unlock()
    if let reader { reader.cancel() } else { Darwin.close(descriptor) }
  }
  deinit { close() }

  func probe(_ e: UInt64, challenge: UInt64) {
    io.async { [weak self] in
      self?.write(MediaPacket.probe(MediaPacket.ping, epoch:e, challenge:challenge), e)
    }
  }
  func sound(_ body:Data,epoch e:UInt64) -> Bool {
    guard e != 0,epoch==e,body.first==MediaPacket.sound,
          body.count<=MediaPacket.mtu-MediaCipher.overhead else{return false}
    let sent=now()
    io.async { [weak self] in
      guard let self,self.epoch==e,now()-sent<0.095 else{return}
      self.write(body,e)
    }
    return true
  }
  func send(_ image: Data, epoch e: UInt64, id: UInt64, protected: Bool, parts: [UInt16]? = nil,
            maySkip: Bool = false, pace: Double = 0) {
    io.async { [weak self] in
      guard let self, self.epoch == e else { return }
      let packets = MediaPacket.fragments(image, epoch:e, id:id, protected:protected, only:parts)
      guard !packets.isEmpty else { return }
      // Replace only unstarted temporal pictures. A partial transmission
      // must finish, unless its epoch or its reference chain is revoked.
      let old = self.batches.count
      self.batches.removeAll { $0.maySkip && $0.offset == 0 }
      if self.batches.count != old {
        self.gate.lock()
        self.counters.discarded += old - self.batches.count
        self.gate.unlock()
      }
      guard self.batches.count < 4 else { self.failure(e); return }
      let priority = parts != nil
      let burst = priority ? 6 : 8
      let count = (packets.count + burst - 1) / burst
      let duration = priority || count < 2 ? 0 : min(0.012, Double(packets.count) * pace)
      let item = Batch(packets:packets,epoch:e,maySkip:maySkip,burst:burst,
                       spacing:duration / Double(count))
      if priority {
        // A small repair releases several already received deltas.
        self.batches.insert(item,at:0)
      } else {
        self.batches.append(item)
      }
      if self.pump == nil { self.drainOutput() }
    }
  }
  private func drainOutput() {
    pump = nil
    while !batches.isEmpty {
      guard batches[0].epoch == epoch else { resetOutput(); return }
      let e = batches[0].epoch
      let nowAt = now()
      if batches[0].offset == 0 { batches[0].began = nowAt }
      let index = batches[0].offset / batches[0].burst
      let due = batches[0].began + Double(index)*batches[0].spacing
      if due-nowAt > 0.00006 {
        let current = serial
        let task = DispatchWorkItem { [weak self] in
          guard let self, self.serial == current else { return }
          self.drainOutput()
        }
        pump = task
        io.asyncAfter(deadline:.now()+(due-nowAt),execute:task)
        return
      }
      let end = min(batches[0].offset+batches[0].burst,batches[0].packets.count)
      for i in batches[0].offset..<end {
        guard write(batches[0].packets[i],e) else { resetOutput(); return }
      }
      if end == batches[0].packets.count { batches.removeFirst() }
      else { batches[0].offset = end }
    }
  }
  func missing(_ id: UInt64, epoch e: UInt64, reply: @escaping ([UInt16]) -> Void) {
    io.async { [weak self] in
      guard let self, self.epoch == e else { return }
      let list = self.assembler.missing(id)
      DispatchQueue.main.async { [weak self] in
        if self?.epoch == e { reply(list.count <= 24 ? list : []) }
      }
    }
  }
  @discardableResult private func write(_ body: Data, _ e: UInt64) -> Bool {
    guard let bytes = cipher?.seal(body) else { failure(e); return false }
    return emit(bytes, e)
  }

  private func emit(_ bytes: Data, _ e: UInt64) -> Bool {
    gate.lock()
    guard active == e, e != 0, !closed else { gate.unlock(); return false }
    let size = bytes.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
      Darwin.send(descriptor,p.baseAddress!,p.count,0)
    }
    if size == bytes.count { counters.sent += 1; counters.sentBytes += size + 28 }
    else { counters.sendErrors += 1 }
    gate.unlock()
    if size != bytes.count { failure(e); return false }
    return true
  }
  private func failure(_ e: UInt64) {
    let t = now()
    guard t-failureAt > 0.15 else { return }
    failureAt = t
    DispatchQueue.main.async { [weak self] in
      if self?.epoch == e { self?.failed?() }
    }
  }
  private func drain() {
    let fd = descriptor
    for _ in 0..<64 {
      let size = buffers.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) -> Int in
        if let ingress {return ingress.read(fd,p)}
        return recv(fd,p.baseAddress!,p.count,0)
      }
      guard size >= 0 else { break }
      let e = epoch
      guard e != 0, size <= MediaPacket.mtu, size > MediaCipher.overhead,
            let body = cipher?.open(Data(buffers.prefix(size))), body.count >= 17,
            body.number(1) as UInt64 == e else { continue }
      let kind = body[body.startIndex]
      let id: UInt64 = body.number(9)
      let sequence: UInt64 = buffers.withUnsafeBytes { UInt64(bigEndian:$0.loadUnaligned(fromByteOffset:4,as:UInt64.self)) }
      if kind != MediaPacket.ping && kind != MediaPacket.sound {ingress?.packet(e,id,sequence)}
      gate.lock()
      counters.valid += 1
      counters.receivedBytes += size + 28
      if sequence < counters.highest { counters.reordered += 1 }
      counters.highest = max(sequence,counters.highest)
      gate.unlock()
      if kind == MediaPacket.sound {
        let receivedAt=now()
        DispatchQueue.main.async { [weak self] in
          guard let self,self.epoch==e,now()-receivedAt<0.15 else{return}
          self.soundReceived?(body,e)
        }
      } else if host {
        guard kind == MediaPacket.pong, body.count == 17 else { continue }
        DispatchQueue.main.async { [weak self] in
          if self?.epoch == e { self?.proved?(id) }
        }
      } else if kind == MediaPacket.ping {
        guard body.count == MediaPacket.header + MediaPacket.chunk else { continue }
        write(MediaPacket.probe(MediaPacket.pong,epoch:e,challenge:id),e)
      } else if let (id,bytes,fixed) = assembler.accept(body,epoch:e,time:now()) {
        let arrival=ingress?.assembled(e,id,bytes.count,fixed)
        DispatchQueue.main.async { [weak self] in
          guard let self, self.epoch == e else { return }
          if let arrival { self.ingress?.delivered(arrival) }
          self.received?(bytes,id,fixed)
        }
      } else if kind == MediaPacket.parity, body.count == MediaPacket.header + MediaPacket.chunk,
                Int(body.number(21) as UInt16) + 1 == MediaPacket.groups(Int(body.number(17) as UInt32)),
                !assembler.missing(id).isEmpty {
        // Allow reordering, then request missing data as soon as the last
        // protection group arrives instead of waiting for another picture.
        io.asyncAfter(deadline:.now()+0.0025) { [weak self] in
          guard let self, self.epoch == e else { return }
          let parts = self.assembler.missing(id)
          guard !parts.isEmpty, parts.count <= 24 else { return }
          DispatchQueue.main.async { [weak self] in
            guard let self, self.epoch == e else { return }
            self.partial?(id,parts)
          }
        }
      }
    }
  }
}
