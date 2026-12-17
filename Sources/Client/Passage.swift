import AppKit
import Metal
import QuartzCore

/// Milestones in a single connection. Only a completed GPU image can release
/// the crest. The other values are positions in the design, not percentages.
enum PassageStage: String {
  case seeking, secure, joined, stream, packet, image, retry
  var reach: Double {
    switch self {
    case .seeking, .retry: return 0.32
    case .secure: return 0.48
    case .joined: return 0.61
    case .stream: return 0.76
    case .packet: return 0.84
    case .image: return 1.0
    }
  }
}

struct PassageMoment {
  let start: Double
  let origin: SIMD2<Float>
  let reduced: Bool
  private(set) var stage = PassageStage.seeking
  private(set) var distance = 0.0
  private var velocity = 0.23
  private var target = PassageStage.seeking.reach
  private var cursor: Double
  private var advancedAt: Double
  private var preparedAt: Double?
  private var visibleAt: Double?
  private var releasedAt: Double?

  init(start: Double, origin: SIMD2<Float>, reduced: Bool) {
    self.start = start
    self.origin = origin
    self.reduced = reduced
    cursor = start
    advancedAt = start
  }
  static func origin(_ point: CGPoint, in rect: CGRect) -> SIMD2<Float> {
    SIMD2(Float(min(1, max(0, (point.x - rect.minX) / rect.width))),
          Float(min(1, max(0, (rect.maxY - point.y) / rect.height))))
  }
  var atEdge: Bool {
    guard stage == .image, let preparedAt else { return false }
    return reduced ? cursor - preparedAt >= 0.045 : distance >= 1
  }
  var leaving: Bool { releasedAt != nil }
  var finished: Bool { releasedAt.map { cursor - $0 >= fadeDuration } ?? false }
  private var fadeDuration: Double { reduced ? 0.12 : 0.32 }
  var resting: Bool { !leaving && cursor - advancedAt > 1.35 && abs(target-distance) < 0.002 }
  mutating func note(_ next: PassageStage, at time: Double) {
    guard next != stage, !leaving else { return }
    advance(to: time)
    // Congestion and retries do not re-fire the gesture. A revoked image
    // folds back to the waiting edge and can no longer open a Space.
    if stage == .image && next != .image {
      preparedAt = nil
      visibleAt = nil
      target = min(distance, PassageStage.packet.reach)
    }
    if next == .image { preparedAt = cursor }
    if next.reach > target || next == .image { advancedAt = cursor }
    target = max(target, next.reach)
    stage = next
  }
  mutating func release(at time: Double) {
    advance(to: time)
    guard atEdge, !leaving else { return }
    releasedAt = cursor
  }
  mutating func visible(at time:Double) {
    guard stage == .image, visibleAt == nil else {return}
    advance(to:time)
    visibleAt=cursor
  }
  mutating func advance(to time: Double) {
    guard time > cursor else { return }
    var dt = min(time-cursor, 2.0)
    cursor = time
    // Preserve momentum across milestones, including several replies in
    // one refresh. No increase in elapsed time can promote a pending stage.
    while dt > 0 {
      let step = min(dt, 1.0/120.0)
      dt -= step
      let gap = target - distance
      if abs(gap) < 0.00001 { distance = target; velocity = 0; break }
      let aim = gap + (stage == .image ? 0.085 : 0)
      let speed = max(-0.58, min(1.10, aim * 5.5))
      velocity += (speed - velocity) * (1 - exp(-step * 13))
      let candidate = distance + velocity * step
      distance = gap > 0 ? min(target, candidate) : max(target, candidate)
      distance = min(1, max(0, distance))
      if distance == target { velocity = 0; break }
    }
  }
  var parameters: SIMD4<Float> {
    var opacity = releasedAt.map { max(0, 1 - (cursor - $0)/fadeDuration) } ?? 1
    // Only an actual presented desktop can start dissolving the edge.
    // Reach zero with the expanding wave so the Space cannot replay it.
    if stage == .image, let visibleAt {
      if reduced {
        opacity=min(opacity,max(0,1-(cursor-visibleAt)/0.035))
      } else {
        opacity=min(opacity,max(0,(1-distance)/0.105))
      }
    }
    let idle = max(0, min(1, (cursor - advancedAt - 0.72)/1.1))
    return SIMD4(Float(distance), Float(max(0, cursor-start)),
                 reduced ? -1 : Float(idle), Float(opacity))
  }
}

/// Premultiplied light only. WindowServer composites this transparent
/// layer over the entire current display, including full-screen apps.
final class PassageGPU {
  let device: MTLDevice
  private let pipeline: MTLRenderPipelineState
  init() throws {
    guard let gpu = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
    device = gpu
    let lib = try gpu.makeLibrary(source: Self.source, options: nil)
    let p = MTLRenderPipelineDescriptor()
    p.vertexFunction = lib.makeFunction(name: "passageVertex")
    p.fragmentFunction = lib.makeFunction(name: "passageFragment")
    p.colorAttachments[0].pixelFormat = .bgra8Unorm
    pipeline = try gpu.makeRenderPipelineState(descriptor: p)
  }
  @discardableResult
  func draw(_ cb: MTLCommandBuffer, into target: MTLTexture, moment: PassageMoment) -> Bool {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return false }
    var canvas = SIMD4(Float(target.width), Float(target.height), moment.origin.x, moment.origin.y)
    var motion = moment.parameters
    e.setRenderPipelineState(pipeline)
    e.setFragmentBytes(&canvas, length: MemoryLayout.size(ofValue: canvas), index: 0)
    e.setFragmentBytes(&motion, length: MemoryLayout.size(ofValue: motion), index: 1)
    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    e.endEncoding()
    return true
  }
  private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    vertex float4 passageVertex(uint i [[vertex_id]]) {
      return float4(float2((i<<1)&2,i&2)*2.0-1.0,0,1);
    }
    inline float bell(float x) { return exp2(-1.442695*x*x); }
    inline float bendMax(float a, float b, float k) {
      float h = max(0.0,k-abs(a-b));
      return max(a,b)+h*h*(0.25/k);
    }
    fragment half4 passageFragment(float4 pos [[position]], constant float4 &canvas [[buffer(0)]],
                                   constant float4 &motion [[buffer(1)]]) {
      const float u = motion.x;
      const float age = motion.y;
      const float dissolve = smoothstep(0.0,1.0,motion.w);
      if (age <= 0.0 || dissolve <= 0.0) return half4(0);
      const float2 uv = pos.xy/canvas.xy;
      const float2 origin = canvas.zw;
      const float pixel = 1.0/min(canvas.x,canvas.y);
      const float2 extent = canvas.xy*pixel;
      const float2 point = (uv-origin)*extent;
      const float r = length(point);
      const float onset = smoothstep(0.0,0.045,age);
      if (motion.z < 0) {
        float a = onset*dissolve*(0.31+0.36*u)*bell(r/0.035)*(1.0-smoothstep(0.05,0.085,r));
        return half4(half3(0.96,0.98,1.0)*half(a),half(a));
      }
      const float rest = smoothstep(0.0,1.0,motion.z);
      const float flow = age*1.14 + u*2.6;
      const float charging = smoothstep(0.005,0.17,u);
      const float release = smoothstep(0.84,1.0,u);
      const float2 farPoint = max(origin,1.0-origin)*extent;
      const float2 scale = float2(0.89,1.095);
      const float depth = length(point*scale);
      const float span = length(farPoint*scale);
      const float stretch = smoothstep(0.035,0.32,u)*(1.0-smoothstep(0.62,0.95,u));
      const float2 unitDir = point*rsqrt(0.031+dot(point,point));
      // Open a tilted, elastic sheet from the point of release. Its leading
      // edge bends around the display instead of passing through the bezel.
      const float2 q = (uv-0.5)*extent;
      const float2 corner = abs(q)-0.5*extent+0.048;
      const float edge = 0.048-length(max(corner,0.0))-min(0.0,max(corner.x,corner.y));
      const float spread = (span+0.065)*u;
      const float sweep = 0.142*unitDir.x*unitDir.y
                        + 0.078*sin(3.8*unitDir.x+0.88*unitDir.y+u*3.2)
                        + 0.054*sin(6.1*point.x-3.9*point.y-1.7*u+0.31*sin(flow))
                        + 0.023*sin(2.8*point.x+8.0*point.y+flow*0.54);
      const float front = depth-spread+stretch*sweep;
      const float inset = (0.004 + 0.012*(1.0-u)) * charging;
      const float arc = bendMax(front,inset-edge,0.006+0.090*charging);
      const float seed = 0.67*bell(r/(0.020+0.031*charging))
                       * (1.0-smoothstep(0.015,0.139,u))*(1.0-smoothstep(0.038,0.085,r));
      if (abs(arc)>0.105 && seed==0.0) return half4(0);

      // One continuous ridge, with a thin hot lip and a feathered return
      // on its inside. Reflections glide along its tangent while awaiting data.
      const float along = 2.65*q.x - 1.45*q.y + 0.78*unitDir.x + 0.31*unitDir.y
                        + 0.29*sin(3.8*q.y+2.2*q.x+0.56*flow);
      const float drift = 0.5 + 0.5*sin(2.06*along-1.15*flow+sin(5.0*q.y+flow*0.57));
      const float fold = 0.5+0.5*cos(3.13*along+1.32*flow-1.9*q.y);
      const float fleck = smoothstep(0.42,0.98,drift);
      const float nearRim = 1.0-smoothstep(0.008,0.098,edge);
      const float structure = 0.004+0.018*fold*(0.28+0.72*drift);
      const float hair = max(0.91*pixel,0.00118)*(0.92+1.14*fleck+0.89*nearRim);
      const float diffused = nearRim*(0.58+0.42*release);
      const float tracing = arc+structure * charging;
      const float falloff = 1.0-smoothstep(0.060,0.105,abs(arc));
      const float aura = bell((arc+0.006)/(0.025+0.028*drift));
      const float rim = bell(arc/hair);
      const float satin = bell((tracing-0.001)/(0.005+0.006*fold));
      const float reflection = bell((tracing-0.001)/(hair*1.5));
      const float fan = 0.125*aura + 0.155*bell(arc/(hair*5.1)) + 0.22*satin
                      + (1.0-0.78*diffused) * ((0.21+0.26*fleck)*rim
                      + (0.12+0.16*fold)*reflection);
      const float gain = mix(0.42,0.99,drift)+0.14*release;
      const float waiting = mix(1.0,0.18+0.58*nearRim,rest);
      const float flood = (0.105+0.28*fleck)*nearRim*aura*(0.36+0.64*u);
      const float light = (fan*gain + flood) * falloff * waiting * charging;
      const float a = min(0.87,seed+light) * onset*dissolve;
      const float3 frost = mix(float3(0.77,0.879,1.0),float3(1.0,0.982,0.963),0.3+0.66*fold);
      const float3 tint = mix(frost,float3(1.0),smoothstep(0.08,0.64,a));
      return half4(half3(tint)*half(a),half(a));
    }
    """
}
/// WindowServer can hold all three drawables across a Space transaction.
/// Ask once off the AppKit thread and sample the latest image on delivery.
final class DrawableSource {
  private let queue: DispatchQueue
  private(set) var waiting = false
  init(_ name: String) {
    queue = DispatchQueue(label: "BlackRemote.drawable." + name, qos: .userInteractive)
  }
  func request(_ layer: CAMetalLayer, then: @escaping (CAMetalDrawable?) -> Void) {
    guard !waiting else { return }
    waiting = true
    queue.async { [weak self] in
      autoreleasepool {
        #if MENU_TEST
          let t = CACurrentMediaTime()
        #endif
        let drawable = layer.nextDrawable()
        #if MENU_TEST
          let delay = CACurrentMediaTime() - t
          if delay > 0.09 { print("Drawable wait", self?.queue.label ?? "", Int(delay * 1000)) }
        #endif
        DispatchQueue.main.async { [weak self] in
          guard let self else { return }
          self.waiting = false
          then(drawable)
        }
      }
    }
  }
}
