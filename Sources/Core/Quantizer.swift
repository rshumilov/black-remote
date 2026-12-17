import Foundation

// This controller receives bytes actually returned by the hardware encoder.
// Very small changes must not cause the next large change to overfill the path.
final class FrameQuantizer {
  private let pixels: Double
  private let lock = NSLock()
  private var state: Double
  private var residual = 0.0, history = 0.0
  private var sequence = 0
  private var lastAllocation=0.0
  private var restart=[Int]()
  init(_ area: Int, _ rate: Int, _ fps: Int) {
    pixels = Double(area)
    let bits = Double(rate) / Double(fps) / pixels
    state = pixels>4_000_000 ? 33 : min(45,max(17,42 - 7*log2(bits / 0.04)))
  }
  func request(_ key: Bool, _ rate: Int, _ fps: Int, refined: Bool) -> Int {
    lock.lock()
    defer { lock.unlock() }
    if refined { return Int(min(34,max(22,30-3*log2(Double(rate)/3_000_000)))) }
    let allocation = Double(rate)/Double(fps)
    if pixels<4_000_000 && lastAllocation>0 {
      let ratio = allocation/lastAllocation
      if ratio<0.76 || ratio>1.48 {
        state = max(18,min(48,state-5.0*log2(ratio)))
        history=0
      }
    }
    lastAllocation=allocation
    let first=sequence==0
    sequence+=1
    if key {
      if pixels > 4_000_000 {return first ? 35 : Int(min(34,max(24,state.rounded())))}
      let pressure=Double(rate)/pixels
      restart.removeAll(keepingCapacity:true)
      if pressure<0.81 && rate<1_100_000 {
        restart=[44,44]
        return min(44,max(42,Int((42-5*log2(pressure/0.87)).rounded())))
      }
      return Int(min(42,max(26,(rate<1_100_000 ? 40 : 38) - 4.7*log2(pressure/1.3))).rounded())
    }
    if !restart.isEmpty {return restart.removeFirst()}
    let result = (state + residual).rounded()
    residual += state - result
    return Int(min(49,max(10,result)))
  }
  func feedback(_ count: Int, _ rate: Int, _ fps: Int) {
    lock.lock()
    defer { lock.unlock() }
    if pixels>4_000_000 {
      if count<1800 || sequence<3 {return}
      let ratio=Double(count*8*fps)/max(1,Double(rate)*0.87)
      let diff=min(2,max(-1.6,log2(max(0.01,ratio))))
      history=0.82*history+0.18*diff
      let change=history>0.20 ? min(1.6,1.35*history) :
                 history < -0.18 ? max(-0.62,0.9*history) : 0
      state=min(42,max(19,state+change))
      return
    }
    guard restart.isEmpty else {return}
    let ratio = Double(count * 8 * fps) / Double(rate)
    let drift = min(2.5,max(-1.5,log2(max(0.01,ratio))))
    history = 0.75*history + 0.25*drift
    state = min(48,max(14,state + min(3.0,max(-1.0,1.28*drift + 0.55*history))))
  }
}
