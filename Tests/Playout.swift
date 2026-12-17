import Foundation

extension Tests {
  // Simulate late decode batches with a deterministic local clock. No window,
  // timers, receiver connections, or system input are required.
  private static func heldPicture(jitter: Double = 0.002) -> (MotionPlayout<Int>, Double, Double, UInt64)? {
    var p = MotionPlayout<Int>()
    var lastShown = 0.0, previousArrival = 0.0, newest: UInt64 = 0
    for i in 1...1200 {
      // Every half second a 90 ms gap is followed by two frames 3 ms
      // apart. Vary delivery either side of the regular schedule.
      let frame = (i - 1) % 25
      let base = 1 + Double((i - 1) / 25) * 0.5
      let variation = frame < 3 ? 0 : (frame.isMultiple(of: 2) ? -jitter : jitter)
      let t = base + (frame == 0 ? 0 : 0.090 + (frame == 1 ? 0 : 0.003 + Double(frame-2)*0.0177)) + variation
      while let due = p.deadline, due < t {
        if p.take(at:due) != nil { lastShown = due }
        if let next = p.deadline, next - lastShown > 0.030, p.depth == 1 {
          return (p, due, lastShown, newest)
        }
        precondition(p.deadline == nil || p.deadline! > due)
      }
      newest = UInt64(i)
      precondition(t > previousArrival)
      previousArrival = t
      if p.offer(i,epoch:1,id:newest,afterInput:0,at:t,bypass:i==1,superseded:false) != nil {
        lastShown = t
      }
      if let next = p.deadline, next - lastShown > 0.030, p.depth == 1 {
        return (p,t,lastShown,newest)
      }
    }
    return nil
  }

  private static func testBursts() {
    typealias Playout = MotionPlayout<Int>
    func feed(_ intervals:[Double], bypass:Int = -1) -> (Playout,Double,UInt64,[Int]) {
      var p = Playout(), id:UInt64 = 1, t = 1.0, depths = [Int]()
      _ = p.offer(1,epoch:1,id:id,afterInput:0,at:t,bypass:true,superseded:false)
      for (i,gap) in intervals.enumerated() {
        t += gap
        while let d=p.deadline, d<t {
          _=p.take(at:d)
          precondition(p.deadline == nil || p.deadline! > d)
        }
        for j in 0..<10 {
          if j>0 { t += 0.001 }
          id += 1
          let repair=i==bypass && j==0
          let out=p.offer(Int(id),epoch:1,id:id,afterInput:0,at:t,
                          bypass:repair,superseded:false)
          if repair {precondition(out?.id==id && p.depth==0)}
          precondition(p.depth<=5)
        }
        depths.append(p.depth)
      }
      return (p,t,id,depths)
    }
    let (queued,t,id,depths) = feed([0.126,0.121,0.125])
    check(depths == [3,4,5], "a fifth slot requires three pauses followed by fast frames")
    let tooLong=feed([0.240,0.130,0.130]).0
    let afterRepair=feed([0.126,0.121,0.125],bypass:1).0
    let irregular=feed([0.126,0.121,0.330,0.120,0.129]).0
    check(tooLong.depth<=4 && afterRepair.depth==5 && irregular.depth<=4,
          "a repair bypasses the queue, a long interruption clears burst history")
    var p=queued
    var last=UInt64(0), limit=t, drained=0
    while let d=p.deadline {
      if let s=p.take(at:d) {
        precondition(s.id>last)
        last=s.id
        limit=d
        drained+=1
      }
      precondition(p.deadline == nil || p.deadline! > d)
    }
    check(drained<=5 && last==id && limit-t<=5.0/60+0.001,
          "a stopped burst drains the final real picture within five refreshes")
    for tracking in [false,true] {
      for offset in 1...97 {
        p=queued
        let event=t+Double(offset)/1000
        while let d=p.deadline,d<event { _=p.take(at:d) }
        _=p.input(42,at:event,tracking:tracking)
        precondition(p.depth<=(tracking ? 0 : 3))
        let sample=p.offer(999,epoch:1,id:id+1,afterInput:42,at:event+0.001,
                           bypass:false,superseded:true)
        precondition(sample?.pixel==999 && sample?.afterInput==42 && p.depth==0 && p.deadline==nil)
      }
    }
    check(true,"194 input phases interrupt a short burst at the first responsive frame")
    p=queued
    let fresh=p.offer(1000,epoch:2,id:1,afterInput:0,at:t+0.002,bypass:true,superseded:false)
    check(fresh?.pixel==1000 && p.depth==0 && p.take(at:t+1)==nil,
          "a new session clears the additional burst reserve")
    p=queued
    for i in 1...80 {
      let a=t+Double(i)/60
      while let d=p.deadline,d<a { _=p.take(at:d) }
      _=p.offer(i,epoch:1,id:id+UInt64(i),afterInput:0,at:a,bypass:false,superseded:false)
      if i>=4 { precondition(p.depth<=4) }
    }
    check(p.depth==0,"an isolated series of bursts cannot hold extra frames indefinitely")
    // An old sample may be emitted after a new input was queued.
    // Its watermark must describe its own pixels, not the latest command.
    p=queued
    _=p.input(53,at:t+0.0001)
    let delayed=p.take(at:p.deadline ?? (t+1))
    check(delayed?.afterInput==0 &&
          p.offer(101,epoch:1,id:id+1,afterInput:53,at:t+0.035,bypass:false,
                  superseded:false)?.afterInput==53,
          "a queued picture never inherits a later release receipt")
  }


  static func testPlayout() {
    testBursts()
    check(Control.wireRevision == 5, "client and 0.5.8 host use wire revision 5")
    var even = MotionPlayout<Int>()
    var immediate = 0
    for i in 1...36_000 {
      let sample = even.offer(i,epoch:3,id:UInt64(i),afterInput:0,at:Double(i)/60,
                              bypass:i==1,superseded:false)
      if sample?.pixel == i && even.deadline == nil { immediate += 1 }
    }
    check(immediate == 36_000, "ten minutes of even 60 Hz video never build a queue")

    var fit = GapForecast()
    let start = 12345.0, cadence = 0.537, duration = 0.092
    var count = 0
    for i in 0..<40 {
      let edge = start + Double(i)*cadence
      if let next = fit.observe(previous:edge-duration, at:edge) {
        if abs(next - edge - cadence + duration) < 1e-7 { count += 1 }
      }
    }
    let expected = start + 40*cadence-duration
    check(count == 33 && fit.covers(expected-0.032) && fit.covers(expected+0.049)
          && !fit.covers(expected-0.034) && !fit.covers(expected+0.051),
          "learn a new period and respect both forecast boundaries")
    var discarded = fit
    discarded.discardIssued()
    check(fit.covers(expected) && !discarded.covers(expected),
          "a reference refresh cancels old predictions")
    var lost = fit
    _ = lost.observe(previous:expected-0.1,at:expected+0.9)
    check(!lost.covers(expected) && !lost.covers(expected+0.9),
          "a stalled decoder clears forecasts")
    for i in 1...240 {
      let t = expected + Double(i)/60
      _ = fit.observe(previous:t-1/60,at:t)
    }
    check(!fit.covers(expected) && !fit.covers(expected+4),
          "predictions expire without replacement when the rhythm disappears")

    check(heldPicture(jitter:0) == nil, "stable intervals suppress a needless extra refresh")
    guard let (waiting, t, shown, id) = heldPicture(), let deadline = waiting.deadline else {
      check(false, "a recurrent burst can reserve the last fresh frame")
      return
    }
    check(deadline > t && deadline <= shown + 2.0/60 + 1e-8 && waiting.depth == 1,
          "at most one extra refresh with a single frame in reserve")
    var p = waiting
    check(p.take(at:deadline)?.id == id && p.deadline == nil && p.take(at:deadline+1) == nil,
          "last static frame is drained once even without further arrivals")
    p = waiting
    var reachedSteady = true
    for i in 1...120 {
      let at = t+0.001+Double(i-1)/60
      while let d = p.deadline, d < at {
        _ = p.take(at:d)
        precondition(p.deadline == nil || p.deadline! > d)
      }
      let fresh = p.offer(i,epoch:1,id:id+UInt64(i),afterInput:0,at:at,bypass:false,superseded:false)
      if i >= 5 && (fresh?.pixel != i || p.deadline != nil) { reachedSteady = false }
    }
    check(reachedSteady, "a false forecast cannot leave a permanent extra display tick")
    for action in [Action.move, .drag, .scroll] {
      p = waiting
      let flushed = p.input(10, at:t+0.0001, tracking:true)
      let first = p.offer(1,epoch:1,id:id+1,afterInput:10,at:t+0.002,bypass:false,superseded:false)
      check(flushed?.id == id && first?.id == id+1 && p.deadline == nil,
            "\(action) flushes even an extended deadline immediately")
    }
    p = waiting
    _ = p.input(12,at:t+0.0001)
    let response = p.offer(2,epoch:1,id:id+1,afterInput:12,at:t+0.002,bypass:false,superseded:true)
    check(response?.id == id+1 && p.take(at:deadline) == nil && p.depth == 0,
          "a click gets its response immediately and cannot replay the held frame")
    p = waiting
    check(p.offer(3,epoch:1,id:id+1,afterInput:0,at:t+0.001,bypass:true,superseded:false)?.id == id+1
          && p.deadline == nil && p.take(at:deadline) == nil, "a repair bypasses smoothing")
    p = waiting
    check(p.offer(4,epoch:2,id:1,afterInput:0,at:t+0.002,bypass:true,superseded:false)?.pixel == 4
          && p.take(at:deadline) == nil && p.depth == 0, "a new epoch forgets all delayed output")
    p = waiting
    let fresh = p.offer(5,epoch:1,id:id+1,afterInput:0,at:t+1,bypass:false,superseded:false)
    check(fresh?.pixel == 5 && p.depth == 0 && p.deadline == nil,
          "the first frame after a silent source is immediate")
    p = waiting
    var ordered = true
    for i in 1...2000 {
      let at = t + Double(i)/120
      let index = UInt64(i)
      _ = p.input(index,at:at,tracking:true)
      let a = p.offer(i,epoch:1,id:id+index,afterInput:index,at:at+0.001,
                      bypass:false,superseded:false)
      if a?.id != id+index || p.depth != 0 || p.deadline != nil { ordered=false }
    }
    check(ordered, "2,000 consecutive tracking updates never wait for the display timer")
  }
}
