import AppKit
import Metal
import QuartzCore

// A single clock drives both the transparent panel and the client's refraction pass.
// Geometry and input always use the original image rectangle.
struct WaveMoment {
  let start: Double
  let anchor: CGFloat
  let returning: Bool
  let reduced: Bool
  var ready: Double?
  var travel: Double { reduced ? 0.35 : returning ? 1.04 : 1.36 }
  var finish: Double {
    if reduced { return start + travel }
    return min(start + travel + 2.2, max(start + travel, (ready ?? .infinity) + 0.32))
  }
  func parameters(at time: Double, width: Int, height: Int, mode: WaveGPU.Mode) -> WaveParameters {
    let t = min(1, max(0, (time - start) / travel))
    let dt = max(0, time - start)
    let tail = max(0, min(1, (finish - time) / (reduced ? 0.2 : 0.38)))
    let level = tail * tail * (3 - 2 * tail) * exp(-max(0, dt - travel) * 1.4)
    return WaveParameters(
      view: SIMD4(Float(width), Float(height), Float(anchor), Float(t)),
      state: SIMD4(returning ? -1 : 1, reduced ? 1 : 0, Float(level), mode.rawValue))
  }
}

struct WaveParameters {
  var view: SIMD4<Float>
  var state: SIMD4<Float>
  var crop = SIMD4<Float>(0, 0, 1, 1)
}

final class WaveGPU {
  enum Mode: Float {
    case light = 0
    case refraction = 1
    case preview = 2
    case glowPreview = 3
  }
  private(set) static var shared: WaveGPU?
  static func warm() {
    guard shared == nil else { return }
    DispatchQueue.global(qos: .userInitiated).async {
      guard let gpu = try? WaveGPU() else { return }
      DispatchQueue.main.async { shared = gpu }
    }
  }
  let device: MTLDevice
  private let pipeline: MTLRenderPipelineState
  private let placeholder: MTLTexture
  init() throws {
    guard let dev = MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
    device = dev
    let lib = try dev.makeLibrary(source: Self.source, options: nil)
    let desc = MTLRenderPipelineDescriptor()
    desc.vertexFunction = lib.makeFunction(name: "fullscreen")
    desc.fragmentFunction = lib.makeFunction(name: "pearl")
    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
    pipeline = try dev.makeRenderPipelineState(descriptor: desc)
    let one = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
    guard let empty = dev.makeTexture(descriptor: one) else {
      throw CocoaError(.featureUnsupported)
    }
    placeholder = empty
  }

  @discardableResult
  func encode(
    _ cmd: MTLCommandBuffer, target: MTLTexture, source: MTLTexture?,
    moment: WaveMoment, time: Double, mode: Mode, crop: SIMD4<Float> = SIMD4(0, 0, 1, 1)
  ) -> Bool {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
    var p = moment.parameters(at: time, width: target.width, height: target.height, mode: mode)
    p.crop = crop
    encoder.setRenderPipelineState(pipeline)
    encoder.setFragmentBytes(&p, length: MemoryLayout<WaveParameters>.stride, index: 0)
    encoder.setFragmentTexture(source ?? placeholder, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    return true
  }

  // Fullscreen triangle. The crest starts at the menu press and expands laterally
  // before crossing the panel. Rays of different widths dissipate at different rates.
  private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params { float4 view; float4 state; float4 crop; };
    vertex float4 fullscreen(uint i [[vertex_id]]) {
      float2 v = float2((i << 1) & 2, i & 2);
      return float4(v * 2.0 - 1.0, 0.0, 1.0);
    }
    inline float bell(float x) { return exp2(-1.442695f*x*x); }
    fragment half4 pearl(float4 pos [[position]], constant Params &p [[buffer(0)]],
                         texture2d<half> image [[texture(0)]]) {
      constexpr sampler linearSampler(coord::normalized,address::clamp_to_edge,filter::linear);
      float2 uv = pos.xy / p.view.xy;
      float2 screenUV = p.crop.xy + uv * p.crop.zw;
      float ratio = (p.view.x / p.view.y) * (p.crop.w / p.crop.z);
      float x = screenUV.x;
      float y = p.state.x < 0.0 ? 1.0 - screenUV.y : screenUV.y;
      float t = p.view.w;
      float a = clamp(p.view.z,0.025f,0.975f);
      float side = (x-a) * ratio;
      float reach = smoothstep(0.03,0.51,t);
      float tension = smoothstep(0.0,0.084,t) * bell((t-0.104)*14.0);
      float k = saturate((t-0.082)*1.095);
      float u = k*k*(3.0-2.0*k);
      float bow = sqrt(side*side+0.025) - 0.158114;
      float width = mix(0.063,0.90,reach);
      float focus = bell(side/width);
      float mouth = max(0.0,1.0 - 0.55*abs(x-a));
      float flow = 0.070*sin(4.3*x+4.0*u+2.6*a)
                 + 0.035*sin(8.8*x-3.9*u-1.8*a)
                 + 0.013*sin(14.0*x+3.7*u);
      float spread = mix(0.85,0.19,reach) * (1.0-0.65*u);
      float peak = sin(3.14159265*u);
      float front = -0.032 + 1.25*u - spread*bow
                  + flow*peak + (a-0.5)*(x-0.5)*0.27*peak + 0.058*tension*focus;
      float s = y-front;
      float edge = max(0.0,min(min(x,1.0-x)*ratio,min(y,1.0-y)));
      float life = smoothstep(0.0,0.084,t) * (1.0-smoothstep(0.81,0.995,t));
      float gain = life * mix(focus,1.0,reach) * (0.6 + 0.4*mouth);
      float ridge = s + 0.002*sin(11.0*x-6.0*u);
      float lobe = 0.94+0.18*sin(8.8*x-5.6*u);
      float w = max(1.25/p.view.y,0.00130*lobe);
      float streak = bell(ridge/w);
      float haze = 0.22*bell(s/0.025)+0.13*bell(s/0.089)+0.08*bell((s+0.080)/0.16);
      float caustic = bell((s+0.018*lobe+flow*0.19)/0.006);
      float glint = bell((ridge+0.006*lobe)/(w*2.4));
      float light = gain*(0.47*streak + 0.14*glint + 0.099*caustic + haze);
      float shade = gain*(0.17*bell((s-0.022)/0.019)+0.048*bell((s+0.070)/0.043));
      float rim = (0.32*exp(-edge*132.0)+0.16*exp(-edge*34.0)+0.063*exp(-edge*11.0));
      float veil = smoothstep(0.0,0.15,t) * smoothstep(-0.23,0.17,-s);
      float sweep = 0.83 + 0.145*sin(7.0*x + 5.0*u - 3.0*y);
      light += p.state.z * rim * sweep * veil + tension*focus*0.26*exp(-y*20.0);
      if (p.state.y > 0.5) {
        light = rim * 0.50 * smoothstep(0.0,0.42,t) * p.state.z;
        shade = 0.0;
      }
      light = clamp(light,0.0,0.94);
      float alpha = light+(1.0-light)*shade;
      half4 glow = half4(half3(0.963h,0.981h,1.0h)*half(light)+half3(0.04h)*half(shade*(1.0-light)),half(alpha));
      if (p.state.w < 0.5) return glow;
      if (p.state.y < 0.5 && p.state.w < 2.5) {
        float lens = (s/0.028)*bell(s/0.041);
        float pull = tension * bell(side*1.6) * exp(-3.8*y);
        float2 shift = float2((0.0019*sin(5.0*x+4.0*u) - 0.0028*side)*lens*gain + pull*side*0.018,
                              (0.0068*lens + 0.0028*bell((s+0.042)/0.035))*gain + pull*0.012);
        float border = min(min(uv.x,1.0-uv.x),min(uv.y,1.0-uv.y));
        uv += float2(shift.x/ratio, shift.y*p.state.x)/p.crop.zw*smoothstep(0.0,0.024,border);
      }
      half4 original = image.sample(linearSampler,uv);
      if (p.state.w < 1.5) return original;
      return original*(1.0h-glow.a)+glow;
    }
    """
}
