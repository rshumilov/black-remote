import CoreVideo
import Metal
import QuartzCore

// Sample the two IOSurface planes in place. One draw handles fitting, luma
// contrast and Y'CbCr conversion. Preserve the original chroma samples.
final class DesktopGPU {
  private(set) static var shared: DesktopGPU?
  private static var compiling=false
  static func warm() {
    guard shared == nil && !compiling else {return}
    compiling=true
    DispatchQueue.global(qos:.userInitiated).async {
      let gpu=try? DesktopGPU()
      DispatchQueue.main.async {shared=gpu;compiling=false}
    }
  }
  let device:MTLDevice
  private let cache:CVMetalTextureCache
  private let pipeline:MTLRenderPipelineState
  init() throws {
    guard let d=MTLCreateSystemDefaultDevice() else { throw CocoaError(.featureUnsupported) }
    device=d
    var c:CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil,nil,d,nil,&c)==kCVReturnSuccess, let c else {
      throw CocoaError(.featureUnsupported)
    }
    cache=c
    let library=try d.makeLibrary(source:Self.shader,options:nil)
    let p=MTLRenderPipelineDescriptor()
    p.vertexFunction=library.makeFunction(name:"desktopVertex")
    p.fragmentFunction=library.makeFunction(name:"desktopFragment")
    p.colorAttachments[0].pixelFormat = .bgra8Unorm
    pipeline=try d.makeRenderPipelineState(descriptor:p)
  }
  private func plane(_ pixel:CVPixelBuffer,_ i:Int,_ format:MTLPixelFormat) -> CVMetalTexture? {
    var r: CVMetalTexture?
    let status=CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixel,nil,format,
      CVPixelBufferGetWidthOfPlane(pixel,i), CVPixelBufferGetHeightOfPlane(pixel,i),i,&r)
    return status==kCVReturnSuccess ? r : nil
  }
  struct Params {
    var box:SIMD4<Float>
    var matrix:SIMD4<Float>
    var ranges:SIMD4<Float>
    var detail:SIMD4<Float>
  }
  // Top-left coordinates in decoded pixels. A section is always a
  // detached, full-resolution crop with both original NV12 planes.
  struct Section {
    let image:CVPixelBuffer
    let x:Int,y:Int
  }
  func draw(_ buffer:CVPixelBuffer,to output:MTLTexture,in rect:CGRect,on cmd:MTLCommandBuffer,
            strength:Float=0.55,section:Section?=nil)->Bool {
    guard output.device.registryID == device.registryID, CVPixelBufferGetPlaneCount(buffer)==2,
      !rect.isEmpty else {return false}
    let fmt=CVPixelBufferGetPixelFormatType(buffer)
    let limited=fmt==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    guard limited || fmt==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {return false}
    let m=CVBufferCopyAttachment(buffer,kCVImageBufferYCbCrMatrixKey,nil) as? String
    let matrix:SIMD4<Float>
    if m == nil || m == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
      matrix=SIMD4(1.5748,-0.187324,-0.468124,1.8556)
    } else if m == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
      matrix=SIMD4(1.402,-0.344136,-0.714136,1.772)
    } else {return false}
    guard let refY=plane(buffer,0,.r8Unorm), let refUV=plane(buffer,1,.rg8Unorm),
          let y=CVMetalTextureGetTexture(refY),let uv=CVMetalTextureGetTexture(refUV) else {return false}
    let pass=MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture=output
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].clearColor=MTLClearColorMake(0,0,0,1)
    pass.colorAttachments[0].storeAction = .store
    guard let e=cmd.makeRenderCommandEncoder(descriptor:pass) else {return false}
    let top=Double(output.height)-rect.maxY
    var p=Params(box:SIMD4(Float(rect.minX),Float(top),1/Float(rect.width),1/Float(rect.height)),
      matrix:matrix,ranges:limited ? SIMD4(16/255,255/219,128/255,255/224) : SIMD4(0,1,128/255,1),
      detail:SIMD4(1/Float(y.width),1/Float(y.height),strength,0))
    e.setViewport(MTLViewport(originX:rect.minX,originY:top,width:rect.width,height:rect.height,znear:0,zfar:1))
    e.setRenderPipelineState(pipeline)
    e.setFragmentTexture(y,index:0)
    e.setFragmentTexture(uv,index:1)
    e.setFragmentBytes(&p,length:MemoryLayout<Params>.stride,index:0)
    e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
    // Reuse the same colour pipeline, sharpen filter and subpixel origin.
    // No extra full-screen texture, draw pass or blend across text edges.
    if let section, section.x>=0,section.y>=0,
       CVPixelBufferGetPlaneCount(section.image)==2,
       CVPixelBufferGetPixelFormatType(section.image)==fmt,
       let ref0=plane(section.image,0,.r8Unorm),let ref1=plane(section.image,1,.rg8Unorm),
       let l=CVMetalTextureGetTexture(ref0),let c=CVMetalTextureGetTexture(ref1),
       section.x<=y.width-l.width,section.y<=y.height-l.height {
      let sx=rect.width/CGFloat(y.width),sy=rect.height/CGFloat(y.height)
      let ax=rect.minX+CGFloat(section.x)*sx,ay=top+CGFloat(section.y)*sy
      let w=CGFloat(l.width)*sx,h=CGFloat(l.height)*sy
      let x0=max(0,Int(ceil(ax-0.5))),y0=max(0,Int(ceil(ay-0.5)))
      let x1=min(output.width,Int(ceil(ax+w-0.5))),y1=min(output.height,Int(ceil(ay+h-0.5)))
      if x0<x1,y0<y1 {
        p.box=SIMD4(Float(ax),Float(ay),1/Float(w),1/Float(h))
        p.detail=SIMD4(1/Float(l.width),1/Float(l.height),strength,0)
        e.setScissorRect(MTLScissorRect(x:x0,y:y0,width:x1-x0,height:y1-y0))
        e.setFragmentTexture(l,index:0)
        e.setFragmentTexture(c,index:1)
        e.setFragmentBytes(&p,length:MemoryLayout<Params>.stride,index:0)
        e.drawPrimitives(type:.triangle,vertexStart:0,vertexCount:3)
        cmd.addCompletedHandler { _ in withExtendedLifetime((section.image,ref0,ref1)) {} }
      }
    }
    e.endEncoding()
    cmd.addCompletedHandler { _ in withExtendedLifetime((buffer,refY,refUV)) {} }
    return true
  }
  static let shader="""
  #include <metal_stdlib>
  using namespace metal;
  struct DisplayParams {float4 box, matrix, ranges, detail;};
  vertex float4 desktopVertex(uint i [[vertex_id]]) {
    return float4(float2((i<<1)&2,i&2)*2.0-1.0,0,1);
  }
  fragment half4 desktopFragment(float4 position [[position]],
        texture2d<float> luma [[texture(0)]],texture2d<float> chroma [[texture(1)]],
        constant DisplayParams& p [[buffer(0)]]) {
    constexpr sampler s(coord::normalized,filter::linear,address::clamp_to_edge);
    float2 t=(position.xy-p.box.xy)*p.box.zw;
    float l=luma.sample(s,t).r;
    if (p.detail.z>0) {
      float2 dx=float2(p.detail.x,0), dy=float2(0,p.detail.y);
      float4 nearY=float4(luma.sample(s,t+dx).r,luma.sample(s,t-dx).r,
                         luma.sample(s,t+dy).r,luma.sample(s,t-dy).r);
      float lo=min(l,min(min(nearY.x,nearY.y),min(nearY.z,nearY.w)));
      float hi=max(l,max(max(nearY.x,nearY.y),max(nearY.z,nearY.w)));
      float weight=saturate(((hi-lo)*p.ranges.y*255.0-12.0)/24.0);
      float limit=36.0/(255.0*p.ranges.y);
      float delta=clamp(p.detail.z*(l-dot(nearY,float4(0.25))),-limit,limit);
      l=clamp(l+weight*delta,lo,hi);
    }
    float y=(l-p.ranges.x)*p.ranges.y;
    float2 uv=(chroma.sample(s,t).rg-p.ranges.zz)*p.ranges.w;
    float3 rgb=y+float3(p.matrix.x*uv.y,dot(uv,p.matrix.yz),p.matrix.w*uv.x);
    return half4(half3(saturate(rgb)),1);
  }
  """
}
