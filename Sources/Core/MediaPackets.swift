import CryptoKit
import Foundation

// The TLS ticket never appears in a datagram. Both participants contribute
// fresh randomness. Neither a reconnect nor a role reversal reuses a key.
// All mutations on this type are confined to one socket's serial queue.
struct MediaCipher {
  private let outgoing: SymmetricKey, incoming: SymmetricKey
  private var sequence: UInt64 = 0, high: UInt64 = 0
  private static let span: UInt64 = 4096
  private var history = [UInt64](repeating: 0, count: Int(span))
  static let overhead = 28
  private static let label = Data("Black Remote media v1".utf8)
  init?(ticket: String, salt: Data, hostPort: UInt16, viewerPort: UInt16, host: Bool) {
    guard let seed = Data(base64Encoded: ticket), seed.count == 32, salt.count == 32,
          hostPort >= 1024, viewerPort >= 1024 else { return nil }
    func key(_ direction: UInt8) -> SymmetricKey {
      var context = Self.label
      context.append(direction)
      context.put(hostPort)
      context.put(viewerPort)
      return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: seed),
        salt: salt, info: context, outputByteCount: 32)
    }
    outgoing = key(host ? 1 : 2)
    incoming = key(host ? 2 : 1)
  }
  mutating func seal(_ body: Data) -> Data? {
    guard !body.isEmpty, body.count <= MediaPacket.mtu - Self.overhead,
          sequence < UInt64(UInt32.max) else { return nil }
    sequence += 1
    var nonce = Data([0x42,0x52,0x44,1])
    nonce.put(sequence)
    guard let iv = try? AES.GCM.Nonce(data: nonce) else { return nil }
    return try? AES.GCM.seal(body, using: outgoing, nonce: iv, authenticating: Self.label).combined
  }
  mutating func open(_ packet: Data) -> Data? {
    guard packet.count > Self.overhead, packet.count <= MediaPacket.mtu,
          packet.number(0) as UInt32 == 0x42524401 else { return nil }
    let number: UInt64 = packet.number(4)
    let slot = Int(number % Self.span)
    guard number > 0, number <= UInt64(UInt32.max),
          (number > high || high - number < Self.span), history[slot] != number,
          let box = try? AES.GCM.SealedBox(combined: packet),
          let bytes = try? AES.GCM.open(box, using: incoming, authenticating: Self.label)
    else { return nil }
    // An unauthenticated future number cannot advance the replay window.
    high = max(number, high)
    history[slot] = number
    return bytes
  }
}

enum MediaPacket {
  static let mtu = 1200, chunk = 1144, maxSize = 224 * 1024
  static let header = 23, overhead = MediaCipher.overhead + header + 28 // IPv4 + UDP
  static let ping: UInt8 = 1, pong: UInt8 = 2, data: UInt8 = 3, parity: UInt8 = 4
  static let sound: UInt8 = 5
  static let stripe = 12
  static func count(_ n: Int) -> Int { (n + chunk - 1) / chunk }
  static func groups(_ n: Int) -> Int { (count(n) + stripe - 1) / stripe }
  static func cost(_ n: Int, protected: Bool) -> Int {
    n + count(n) * overhead + (protected ? groups(n) * (chunk + overhead) : 0)
  }
  static func probe(_ kind: UInt8, epoch: UInt64, challenge: UInt64) -> Data {
    var bytes = Data([kind])
    bytes.put(epoch)
    bytes.put(challenge)
    // Prove the entire datagram size before allowing the first media byte.
    if kind == ping { bytes.count = header + chunk }
    return bytes
  }
  private static func prefix(_ kind: UInt8, _ epoch: UInt64, _ id: UInt64,
                             _ size: Int, _ index: Int) -> Data {
    var bytes = Data(capacity: header + chunk)
    bytes.append(kind)
    bytes.put(epoch)
    bytes.put(id)
    bytes.put(UInt32(size))
    bytes.put(UInt16(index))
    return bytes
  }
  static func fragments(_ picture: Data, epoch: UInt64, id: UInt64,
                        protected: Bool, only: [UInt16]? = nil) -> [Data] {
    guard id != 0, epoch != 0, !picture.isEmpty, picture.count <= maxSize else { return [] }
    let n = count(picture.count), stripes = groups(picture.count)
    var output = [Data]()
    output.reserveCapacity(n + stripes)
    var check = protected && only == nil
      ? [Data](repeating: Data(count: chunk), count: stripes) : []
    for i in 0..<n {
      if let only, !only.contains(UInt16(i)) { continue }
      let start = i * chunk
      let len = min(chunk, picture.count - start)
      var fragment = prefix(data, epoch, id, picture.count, i)
      picture.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
        let from = input.baseAddress!.advanced(by: start)
        fragment.append(from.assumingMemoryBound(to: UInt8.self), count: len)
        if !check.isEmpty {
          check[i % stripes].withUnsafeMutableBytes { ptr in mix(ptr.baseAddress!, from, len) }
        }
      }
      output.append(fragment)
    }
    // Continue the same stripe rotation across the data/parity boundary.
    // A burst up to the stripe count then removes at most one member
    // per stripe, even when the last data group was incomplete.
    for offset in check.indices {
      let i = (n + offset) % stripes
      var packet = prefix(parity, epoch, id, picture.count, i)
      packet.append(check[i])
      output.append(packet)
    }
    return output
  }
  // Consecutive losses affect different stripes on a large frame. Each
  // protection packet repairs one absent fragment without a round trip.
  static func mix(_ target: UnsafeMutableRawPointer, _ source: UnsafeRawPointer, _ length: Int) {
    var i = 0
    while i + 8 <= length {
      let x = target.loadUnaligned(fromByteOffset: i, as: UInt64.self)
      let y = source.loadUnaligned(fromByteOffset: i, as: UInt64.self)
      target.storeBytes(of: x ^ y, toByteOffset: i, as: UInt64.self)
      i += 8
    }
    while i < length {
      let x = target.load(fromByteOffset: i, as: UInt8.self)
      let y = source.load(fromByteOffset: i, as: UInt8.self)
      target.storeBytes(of: x ^ y, toByteOffset: i, as: UInt8.self)
      i += 1
    }
  }
}

private final class MediaAssembly {
  let size: Int, opened: Double
  private var bytes: Data, received: [Bool], sums: [Int:Data] = [:]
  private var left: Int, stripes: Int
  private(set) var fixed = 0
  init(_ size: Int, _ t: Double) {
    self.size = size
    opened = t
    bytes = Data(count: size)
    left = MediaPacket.count(size)
    received = [Bool](repeating: false, count: left)
    stripes = MediaPacket.groups(size)
  }
  var missing: [UInt16] { received.indices.filter { !received[$0] }.map(UInt16.init) }
  func accept(_ body: Data, _ index: Int, _ parity: Bool) -> Data? {
    let chunk = MediaPacket.chunk
    if parity {
      guard sums[index] == nil else { return nil }
      sums[index] = Data(body.suffix(chunk))
    } else {
      guard !received[index] else { return nil }
      let pos = index * chunk
      let length = min(chunk, size-pos)
      bytes.withUnsafeMutableBytes { target in
        body.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
          memcpy(target.baseAddress!.advanced(by: pos), p.baseAddress!.advanced(by: MediaPacket.header), length)
          return ()
        }
      }
      left -= 1
      received[index] = true
    }
    let group = index % stripes
    if left > 0, var sum = sums[group] {
      var absent: Int?
      for i in stride(from: group, to: received.count, by: stripes) where !received[i] {
        guard absent == nil else { return nil }
        absent = i
      }
      if let slot = absent {
        bytes.withUnsafeMutableBytes { buffer in
          sum.withUnsafeMutableBytes { block in
            for i in stride(from: group, to: received.count, by: stripes) where i != slot {
              MediaPacket.mix(block.baseAddress!, buffer.baseAddress!.advanced(by: i*chunk), min(chunk,size-i*chunk))
            }
            memcpy(buffer.baseAddress!.advanced(by: slot*chunk), block.baseAddress!, min(chunk,size-slot*chunk))
          }
        }
        received[slot] = true
        fixed += 1
        left -= 1
      }
      sums.removeValue(forKey: group)
    }
    return left == 0 ? bytes : nil
  }
}

// Only authenticated fragments for the active epoch reach this table.
// Even a peer sending a stream of incomplete frames cannot grow it.
struct MediaAssembler {
  static let limit = 12
  private var frames = [UInt64:MediaAssembly]()
  private var delivered = [UInt64]()
  private(set) var highest: UInt64 = 0
  var count: Int { frames.count }
  func missing(_ id: UInt64) -> [UInt16] { frames[id]?.missing ?? [] }
  mutating func accept(_ packet: Data, epoch: UInt64, time: Double) -> (UInt64, Data, Int)? {
    guard packet.count > MediaPacket.header,
          packet.number(1) as UInt64 == epoch, epoch > 0 else { return nil }
    let kind = packet[packet.startIndex]
    let id: UInt64 = packet.number(9)
    let total = Int(packet.number(17) as UInt32), index = Int(packet.number(21) as UInt16)
    guard id > 0, total > 0, total <= MediaPacket.maxSize,
          id >= highest || highest - id < 32, !delivered.contains(id) else { return nil }
    let parity = kind == MediaPacket.parity
    if parity {
      guard index < MediaPacket.groups(total), packet.count == MediaPacket.header + MediaPacket.chunk else { return nil }
    } else {
      guard kind == MediaPacket.data, index < MediaPacket.count(total),
            packet.count == MediaPacket.header + min(MediaPacket.chunk, total-index*MediaPacket.chunk)
      else { return nil }
    }
    highest = max(highest,id)
    let frame: MediaAssembly
    if let existing = frames[id] {
      guard existing.size == total else { return nil }
      frame = existing
    } else {
      frames = frames.filter { time-$0.value.opened < 0.8 && highest-$0.key < 32 }
      if frames.count >= Self.limit, let oldest = frames.keys.min() {
        guard id > oldest else { return nil }
        frames.removeValue(forKey: oldest)
      }
      frame = MediaAssembly(total,time)
      frames[id] = frame
    }
    guard let bytes = frame.accept(packet,index,parity) else { return nil }
    frames.removeValue(forKey: id)
    delivered.append(id)
    delivered.removeAll { highest-$0 >= 32 }
    return (id, bytes, frame.fixed)
  }
}
