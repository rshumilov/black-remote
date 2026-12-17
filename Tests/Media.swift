import Foundation

extension Tests {
  static func testMedia() {
    let secret = Pair.random().base64EncodedString(), salt = Pair.random()
    func keys(_ host: Bool, _ port: UInt16 = 39002, _ mix: Data? = nil) -> MediaCipher {
      MediaCipher(ticket:secret,salt:mix ?? salt,hostPort:39001,viewerPort:port,host:host)!
    }
    var tx = keys(true), rx = keys(false), reflection = keys(true)
    var wrongPort = keys(false,39003), fresh = keys(false,39002,Pair.random())
    let body = MediaPacket.probe(MediaPacket.ping,epoch:1,challenge:7)
    let first = tx.seal(body)!, second = tx.seal(body)!
    check(first != second && first.count <= 1200 && tx.seal(Data(count:1173)) == nil, "UDP bounded unique nonces")
    check(reflection.open(first) == nil && wrongPort.open(first) == nil && fresh.open(first) == nil,
          "UDP direction, session and endpoint separation")
    var changed = first
    changed[11] ^= 0x40
    var tagged = first
    tagged[tagged.count-1] ^= 33
    check(rx.open(changed) == nil && rx.open(tagged) == nil && rx.open(Data(first.prefix(11))) == nil,
          "UDP altered nonce, tag and truncation rejected")
    check(rx.open(second) == body && rx.open(first) == body && rx.open(first) == nil,
          "UDP valid reorder once, replay refused")
    let held = tx.seal(Data([0]))!
    var boundary = Data()
    for _ in 0..<4096 { boundary = tx.seal(Data([2]))! }
    check(rx.open(boundary) != nil && rx.open(held) == nil, "UDP old counter falls outside the replay window")
    var bad = keys(false)
    var distant = boundary
    distant[distant.count-1] ^= 4
    check(bad.open(distant) == nil && bad.open(first) == body, "UDP unauthenticated jump cannot poison the window")
    let single = MediaPacket.chunk
    for size in [1,15,single-1,single,single+1,12*single+19,53*single,MediaPacket.maxSize] {
      let image = Data((0..<size).map { UInt8(truncatingIfNeeded:$0 &* 47) })
      let packets = MediaPacket.fragments(image,epoch:3,id:54,protected:true)
      let stripe = MediaPacket.groups(size)
      var assembly = MediaAssembler()
      var result: (UInt64,Data,Int)?
      // Lose consecutive data slices, deliver parity first, duplicate
      // every remaining packet. Successful output must be byte exact.
      for i in packets.indices.reversed() where i >= stripe {
        precondition(packets[i].count + MediaCipher.overhead <= MediaPacket.mtu)
        precondition(assembly.accept(packets[i],epoch:4,time:1) == nil)
        if let ready = assembly.accept(packets[i],epoch:3,time:1) {
          precondition(result == nil)
          result = ready
        }
        precondition(assembly.accept(packets[i],epoch:3,time:1) == nil)
      }
      check(result?.0 == 54 && result?.1 == image && result?.2 == stripe &&
        packets.reduce(0,{$0+$1.count+MediaCipher.overhead+28}) == MediaPacket.cost(size,protected:true),
        "UDP parity, exact output and wire accounting \(size)")
    }
    var complete = true, cases = 0
    for count in [1, 2, 13, 17, 25, 26, 31, 33, 40, 56, 67, 97, 117] {
      let sample = Data((0..<(count*single-37)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
      let packets = MediaPacket.fragments(sample,epoch:10,id:3,protected:true)
      let groups = MediaPacket.groups(sample.count)
      for lost in 1...groups {
        // Interior stripes repeat. Exercise both sides of the seam and
        // each possible span across it with the real receiver.
        for start in max(0,count-groups)...(packets.count-lost) {
          var assembly = MediaAssembler(), recovered:Data?
          for i in packets.indices where i<start || i>=start+lost {
            if let result=assembly.accept(packets[i],epoch:10,time:0.1) { recovered=result.1 }
          }
          complete = complete && recovered == sample
          cases+=1
        }
      }
    }
    check(complete && cases>100,"UDP contiguous loss through parity boundary, \(cases) placements")
    let original = Data(repeating:0x9d,count:single*9+77)
    let full = MediaPacket.fragments(original,epoch:5,id:8,protected:true)
    var partial = MediaAssembler()
    for item in full.dropFirst(2) { precondition(partial.accept(item,epoch:5,time:2) == nil) }
    let piece = MediaPacket.fragments(original,epoch:5,id:8,protected:false,only:[1])
    check(partial.missing(8) == [0,1] && piece.count == 1 &&
          partial.accept(piece[0],epoch:5,time:2)?.1 == original,
          "UDP partial selective repair after two missing fragments")
    var invalid = full[0]
    invalid[21] = 0xff
    var tooLarge = full[0]
    tooLarge[17] = 0x7f
    var limited = MediaAssembler()
    check(limited.accept(invalid,epoch:5,time:0) == nil &&
          limited.accept(tooLarge,epoch:5,time:0) == nil &&
          limited.accept(Data(full[0].dropLast()),epoch:5,time:0) == nil && limited.count == 0,
          "UDP invalid size and fragment index cannot allocate an image")
    for id in UInt64(1)...90 {
      let part = MediaPacket.fragments(original,epoch:5,id:id,protected:false,only:[0])[0]
      precondition(limited.accept(part,epoch:5,time:2) == nil)
    }
    check(limited.count <= MediaAssembler.limit, "UDP incomplete image window bounded")

    func sample(_ id:UInt64, _ parent:UInt64 = 0, skip:Bool=false, recover:Bool=false)->MediaOrder.Sample {
      var data=Data([Codec.hevc.rawValue])
      data.put(UInt64(4)); data.put(id)
      if parent == 0 { data.append(1); data.put(UInt32(1)); data.append(1) }
      else { data.append(0x40 | (skip ? 0x20:0) | (recover ? 0x10:0)); data.put(parent) }
      data.append(42)
      let pic = Picture(data)!
      precondition(pic.data == data)
      return .init(frame:pic,received:1,size:data.count)
    }
    var q = MediaOrder()
    var response = sample(2,1).frame
    response.afterInput = 82
    var emptyOrdinal = response.data
    emptyOrdinal.replaceSubrange(26..<34,with:Data(count:8))
    check(Picture(response.data)?.afterInput == 82 && Picture(emptyOrdinal) == nil &&
          Picture(Data(response.data.prefix(30))) == nil,
          "authenticated picture carries only a validated command ordinal")
    var output = MotionPlayout<Int>()
    func offer(_ id: UInt64, _ time: Double, action: UInt64 = 0, epoch: UInt64 = 1,
               bypass: Bool = false, obsolete: Bool = false) -> UInt64? {
      output.offer(Int(id),epoch:epoch,id:id,afterInput:action,at:time,
                   bypass:bypass,superseded:obsolete)?.id
    }
    check((1...120).allSatisfy { offer(UInt64($0),Double($0)/60) == UInt64($0) }
          && output.deadline == nil,"even 60 Hz has no artificial wait")
    check(offer(121,2.1) == 121 && offer(122,2.104) == nil && offer(123,2.108) == nil &&
          offer(124,2.111) == nil && offer(125,2.113) == nil && output.depth == 3 &&
          output.take(at:2.1168)?.id == 123 && output.depth == 2,
          "reordered burst keeps only current and two spares")
    check(output.input(37,at:2.117) == nil && output.depth == 2 &&
          offer(126,2.118,action:36) == nil &&
          offer(127,2.122,action:37,obsolete:true) == 127 && output.deadline == nil,
          "a click preserves motion until its first actual response, even within a decoded burst")
    check(offer(128,2.123) == nil && output.take(at:2.140)?.id == 128 &&
          output.take(at:2.141) == nil && output.depth == 0,
          "playout drains the last delta exactly once without another arrival")
    check(offer(129,2.145) == nil && offer(130,2.148) == nil &&
          output.take(at:2.23)?.id == 130 && output.depth == 0,
          "late scheduling cannot rewind a still image")
    check(offer(131,2.232) == nil && offer(132,2.234,bypass:true) == 132 &&
          output.depth == 0 && offer(133,2.240) == nil &&
          offer(1,2.245,epoch:2,bypass:true) == 1 && output.take(at:2.4) == nil,
          "IDR, repair and ownership changes discard held pictures")
    check(offer(2,2.5,epoch:2) == 2 && offer(3,2.504,epoch:2) == nil &&
          offer(4,2.508,epoch:2) == nil &&
          output.input(38,at:2.510,tracking:true)?.id == 4 &&
          offer(5,2.512,action:37,epoch:2) == 5 &&
          offer(6,2.515,action:38,epoch:2) == 6 && output.depth == 0,
          "tracking flushes immediately and its response never waits for a display slot")
    check(offer(7,2.72,epoch:2) == 7 && offer(8,2.721,epoch:2) == nil &&
          offer(9,2.722,epoch:2) == nil && offer(10,2.723,epoch:2) == nil &&
          offer(11,2.724,epoch:2) == nil && output.depth == 3,
          "recent interaction prevents extra idle buffering")
    check(offer(12,2.95,epoch:2,bypass:true) == 12 &&
          offer(13,3.16,epoch:2,bypass:true) == 13 &&
          offer(14,3.39,epoch:2,bypass:true) == 14 &&
          (15...20).allSatisfy {offer(UInt64($0),3.39+Double($0-14)*0.001,epoch:2)==nil} &&
          output.depth == 4 && output.input(40,at:3.398) == nil && output.depth == 3 &&
          offer(21,3.402,action:40,epoch:2) == 21 && output.depth == 0,
          "recurrent passive bursts allow one more slot, released on the next click")
    check(offer(22,3.406,epoch:2) == nil && output.input(41,at:3.410)?.id == 22 &&
          output.deadline == nil && offer(23,3.414,action:41,epoch:2) == 23 &&
          offer(24,4.01,epoch:2) == 24 && output.deadline == nil,
          "rapid commands and the first frame after silence are immediate")
    q.insert(sample(1))
    precondition(q.next()?.frame.id == 1)
    q.insert(sample(5,3))
    check(q.next() == nil && q.missing == 3,"decoder waits for required base")
    q.insert(sample(2,1,skip:true))
    q.insert(sample(3,1))
    check(q.next()?.frame.id == 3 && q.next()?.frame.id == 5 && q.skipped == 1,
          "decoder skips superseded temporal frame without blocking a base")
    q.insert(sample(4,3,skip:true))
    q.insert(sample(11,9))
    q.insert(sample(13,5,recover:true))
    q.insert(sample(12,11,skip:true))
    check(q.next()?.frame.id == 13 && q.next() == nil && q.base == 13,
          "confirmed LTR replaces missing chain, stale packets ignored")
    q.insert(sample(16))
    precondition(q.next()?.frame.id == 16)
    q.insert(sample(17,13,recover:true))
    q.insert(sample(18,16,skip:true))
    check(q.next()?.frame.id == 18 && q.base == 16 && q.next() == nil,
          "prior encoder cannot revive and final disposable remains visible")
    var lineage=MediaOrder()
    lineage.insert(sample(100))
    precondition(lineage.next()?.frame.id == 100)
    lineage.insert(sample(106,105,skip:true))
    lineage.insert(sample(108,107))
    lineage.insert(sample(109,108,skip:true))
    check(lineage.missing == 107 && lineage.next() == nil,
          "a retired gap cannot hide the missing parent of a newer reference chain")
    let repair = sample(107,100,recover:true)
    lineage.insert(repair)
    check(lineage.next()?.frame.id == 107 && lineage.next()?.frame.id == 108 &&
          lineage.next()?.frame.id == 109 && lineage.missing == nil,
          "recovered LTR unblocks its descendants in order")
    lineage.insert(repair)
    check(lineage.next()==nil && lineage.count==0 && lineage.base==108,
          "late reliable copy cannot replay a repair or its output")
    var backup=ReferenceBackup()
    let body107=repair.frame.data
    let repairBudget=MediaPacket.cost(body107.count,protected:true)
    backup.remember(body107,epoch:4,id:107,at:1)
    check(backup.claim(106,epoch:4,at:1.02,budget:repairBudget)==nil &&
          backup.claim(107,epoch:5,at:1.03,budget:repairBudget)==nil &&
          backup.claim(107,epoch:4,at:1.04,budget:repairBudget-1)==nil &&
          backup.claim(107,epoch:4,at:1.05,budget:repairBudget)==body107 &&
          backup.claim(107,epoch:4,at:1.06,budget:repairBudget)==nil,
          "only one exact, timely in-budget recovery per confirmed path")
    backup.remember(body107,epoch:4,id:107,at:2)
    backup.expire(2.02,through:108)
    check(backup.claim(107,epoch:4,at:2.03,budget:repairBudget)==nil,
          "acknowledging a newer child invalidates its repair")
    backup.remember(body107,epoch:4,id:107,at:3)
    check(backup.claim(107,epoch:4,at:3.23,budget:repairBudget)==nil,
          "delayed loss notices cannot resend obsolete references")
    var invalidPicture = sample(3,1,skip:true).frame.data
    invalidPicture[17] |= 0x10
    check(Picture(invalidPicture) == nil && Picture(Data(invalidPicture.prefix(19))) == nil,
          "contradictory picture metadata rejected")
    var retry = DatagramRecovery()
    check(!DatagramRecovery.expired(sinceCredit:0.4,controlAge:0.38,rtt:0.008) &&
          DatagramRecovery.expired(sinceCredit:0.4,controlAge:0.02,rtt:0.008) &&
          DatagramRecovery.expired(sinceCredit:1.4,controlAge:1.36,rtt:0.008),
          "distinguish simultaneous silence from one-way media failure with bounded tail")
    let probeOne = retry.retry(after:1), probeTwo = retry.retry(after:2)
    retry.stable()
    check(probeOne < 1.2 && probeTwo >= 2.5 && retry.retry(after:15) < 16,
          "probe soon after isolated loss, back off repeated failures, reset on stable traffic")
    let delays=(0...14).map { DatagramRecovery.probeDelay(sent:$0,quick:true) }
    let backoff=(1...7).map { DatagramRecovery.probeDelay(sent:$0,quick:false) }
    check(delays == [0.04,0.04,0.04,0.04,0.06,0.08,0.1,0.12]+backoff &&
          backoff == [0.14,0.28,0.65,2,8,20,20],
          "early path checks do not skip levels of the regular backoff")
    let live=(0...12).filter {
      DatagramRecovery.probeAllowed(sent:$0,started:1,lastCredit:1.02,now:1.3)
    }
    let stuck=(0...12).filter {
      DatagramRecovery.probeAllowed(sent:$0,started:1,lastCredit:0.9,now:1.3)
    }
    check(live==Array(0..<4) && stuck==Array(0..<8) &&
          !DatagramRecovery.probeAllowed(sent:1,started:1,lastCredit:0.9,now:1.651),
          "only a stalled backup gets the finite second group of early path checks")
    var budget = PathRhythm()
    for i in 1...80 { budget.credit(Double(i)/60,after:0.012) }
    check(budget.rate(40_000_000,at:2,pixels:5_000_000) == 40_000_000,
          "quiet network keeps the complete encoding budget")
    budget.credit(2,after:0.084)
    budget.credit(2.6,after:0.076)
    check(budget.rate(40_000_000,at:3,pixels:5_000_000) == 20_000_000 &&
          budget.rate(2_500_000,at:3,pixels:5_000_000) == 2_500_000,
          "recurrent delayed deliveries shrink bursts without increasing weak-link traffic")
    check(budget.rate(40_000_000,at:6.6,pixels:5_000_000) == 30_000_000 &&
          budget.rate(40_000_000,at:8,pixels:5_000_000) == 40_000_000,
          "motion budget opens gradually after the path stabilizes")
  }
}
