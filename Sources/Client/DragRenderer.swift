import CoreVideo
import Metal
import QuartzCore

// All coordinates are integer pixels of the drawable. The union of captured
// portions is kept in window coordinates, separately from the desktop.
struct DragCoverage {
  private struct Column {
    var top:Int, bottom:Int
  }
  private struct Range2D {
    var left:Int, right:Int
    let top:Int, bottom:Int
  }
  private var limits:CGRect?
  private var columns=[Column](), allowed=[Range2D]()
  private var complete=false, cropped=false
  private var last:CGPoint?, aim:CGPoint?
  private(set) var needsCatchUp=false
  private let screen:CGRect, window:CGRect
  init(screen:CGSize,window:CGSize) {
    self.screen=CGRect(origin:.zero,size:screen)
    self.window=CGRect(origin:.zero,size:window)
  }
  mutating func see(_ box:CGRect) {
    guard box.size==window.size,box.integral==box else {return}
    let part=box.intersection(screen).offsetBy(dx:-box.minX,dy:-box.minY)
    guard !part.isEmpty else {return}
    // Every area of the desktop outside the intersection of observed
    // windows was seen at least once. Keep unknown pixels covered.
    let point=CGRect(origin:box.origin,size:.zero)
    limits=limits?.union(point) ?? point
    if part != window {cropped=true}
    if complete {return}
    if part==window {
      complete=true
      columns.removeAll();allowed.removeAll()
      return
    }
    let w=Int(window.width),h=Int(window.height)
    if columns.isEmpty {columns=Array(repeating:Column(top:h,bottom:0),count:w)}
    let a=Int(part.minY), b=Int(part.maxY)
    var changed=false
    for x in Int(part.minX)..<Int(part.maxX) {
      let old=columns[x]
      if old.top<=a && b<=old.bottom {continue}
      // Only contiguous intervals can be combined. Prefer the present
      // one if there is an unseen gap. Never interpolate across a gap.
      if old.bottom<a || b<old.top {
        columns[x]=Column(top:a,bottom:b)
      } else {
        columns[x]=Column(top:min(a,old.top),bottom:max(b,old.bottom))
      }
      changed=true
    }
    if changed {rebuild()}
  }

  // Sweep once whenever coverage grows. Each legal horizontal position
  // has one interval of vertical positions. Two monotonic queues find
  // the strongest upper and lower bounds across the visible columns.
  private mutating func rebuild() {
    let w=Int(window.width), h=Int(window.height)
    let sw=Int(screen.width),sh=Int(screen.height)
    var high=[Int](),low=[Int](),i=0,j=0,end=0
    high.reserveCapacity(w);low.reserveCapacity(w)
    allowed.removeAll(keepingCapacity:true)
    for x in stride(from:sw-1,through:1-w,by:-1) {
      while end<min(w,sw-x) {
        let c=columns[end]
        while high.count>i && columns[high.last!].top<=c.top {high.removeLast()}
        while low.count>j && columns[low.last!].bottom>=c.bottom {low.removeLast()}
        high.append(end);low.append(end);end+=1
      }
      while high[i] < -x {i+=1}
      while low[j] < -x {j+=1}
      let start=columns[high[i]].top,stop=columns[low[j]].bottom
      guard start<h,stop>0 else {continue}
      let t=stop<h ? sh-stop : -h
      let b=start>0 ? -start : sh
      guard t<=b else {continue}
      if let f=allowed.last,f.left==x+1,f.top==t,f.bottom==b {
        allowed[allowed.count-1].left=x
      } else {
        allowed.append(Range2D(left:x,right:x,top:t,bottom:b))
      }
    }
    if allowed.count==1,let only=allowed.first,only.left==1-w,only.right==sw-1,
       only.top == -h,only.bottom==sh {
      complete=true
      columns.removeAll();allowed.removeAll()
    }
  }

  // Bound corrections after a gap or a change in the known region.
  // Real pointer travel is always permitted at its measured speed.
  mutating func target(_ wanted:CGPoint,current:CGPoint,hz:Int=60)->CGPoint {
    needsCatchUp=false
    guard let limits,abs(wanted.x)<=screen.width*3,abs(wanted.y)<=screen.height*3 else {return current}
    let u=Int(wanted.x.rounded()),v=Int(wanted.y.rounded())
    let prev=last ?? current
    if !cropped && window.width<0.8*screen.width && window.height<0.78*screen.height {
      let p=CGPoint(x:max(limits.minX,min(limits.maxX,CGFloat(u))),
                    y:max(limits.minY,min(limits.maxY,CGFloat(v))))
      last=p;aim=CGPoint(x:u,y:v)
      return p
    }
    let factor=0.066*60/Double(max(60,min(hz,120)))
    let allowance=max(1,Int((factor*screen.width).rounded()))
    let dx=u-Int(aim?.x ?? CGFloat(u)),dy=v-Int(aim?.y ?? CGFloat(v))
    let px=Int(prev.x),py=Int(prev.y)
    let r2=max(allowance*allowance,dx*dx+dy*dy)
    // saveVisible leaves a two-pixel margin around each observed window.
    // If two such expanded boxes are disjoint then every background pixel
    // has been observed. Only the document and front panels still need to
    // be checked. Never extend over the top edge into the system menu.
    let seenDesktop = limits.width >= window.width+4 || limits.height >= window.height+4
    let proposed=CGRect(origin:CGPoint(x:u,y:v),size:window.size)
    let expand = seenDesktop && complete && proposed.minY >= limits.minY &&
      DragBounds.visible(proposed,in:screen)
    let left=expand ? min(u,Int(limits.minX)) : Int(limits.minX)
    let right=expand ? max(u,Int(limits.maxX)) : Int(limits.maxX)
    let top=Int(limits.minY),bottom=expand ? max(v,Int(limits.maxY)) : Int(limits.maxY)
    let rx=u-px,ry=v-py
    let ratio=min(1,sqrt(Double(r2)/Double(max(rx*rx+ry*ry,1))))
    var result=current,best=Int.max,capped=false
    func tryPoint(_ x:Int,_ y:Int,_ limited:Bool) {
      let score=(x-u)*(x-u)+(y-v)*(y-v)
      if score<best {
        result=CGPoint(x:x,y:y);best=score;capped=limited
      }
    }
    func consider(_ a:Int,_ b:Int,_ c:Int,_ d:Int) {
      let x1=max(a,left),x2=min(b,right),y1=max(c,top),y2=min(d,bottom)
      guard x1<=x2,y1<=y2 else {return}
      let x=max(x1,min(x2,u)),y=max(y1,min(y2,v))
      if (x-px)*(x-px)+(y-py)*(y-py)<=r2 {tryPoint(x,y,false);return}
      let tx=px+Int(Double(rx)*ratio),ty=py+Int(Double(ry)*ratio)
      if x1<=tx && tx<=x2 && y1<=ty && ty<=y2 {tryPoint(tx,ty,true);return}
      // The nearest legal point lies on the circle or on a rectangle
      // edge. Stay inside both regions, even at a diagonal corner.
      for x in [x1,x2] {
        let n=r2-(x-px)*(x-px)
        guard n>=0 else {continue}
        let r=Int(sqrt(Double(n))),lo=max(y1,py-r),hi=min(y2,py+r)
        if lo<=hi {tryPoint(x,max(lo,min(hi,v)),true)}
      }
      for y in [y1,y2] {
        let n=r2-(y-py)*(y-py)
        guard n>=0 else {continue}
        let r=Int(sqrt(Double(n))),lo=max(x1,px-r),hi=min(x2,px+r)
        if lo<=hi {tryPoint(max(lo,min(hi,u)),y,true)}
      }
    }

    if complete {
      consider(left,right,top,bottom)
    } else {
      for r in allowed {
        consider(r.left,r.right,r.top,r.bottom)
        if best==0 {break}
      }
    }
    needsCatchUp=capped && result != prev
    last=result;aim=CGPoint(x:u,y:v)
    return result
  }
}

// Position is local. The page, chrome, and background are all from decoded
// video. No extra capture of obscured content, app state, or the local desktop.
final class DragRenderer {
  private static var shared: Pipelines?
  private static var warming = false
  static func warm(_ device: MTLDevice) {
    guard !warming, shared == nil else { return }
    warming = true
    DispatchQueue.global(qos:.userInitiated).async {
      let pipelines = try? Pipelines(device)
      DispatchQueue.main.async { shared=pipelines; warming=false }
    }
  }
  struct Pipelines {
    let update, translate: MTLComputePipelineState
    init(_ device: MTLDevice) throws {
      let library = try device.makeLibrary(source:shader,options:nil)
      guard let a=library.makeFunction(name:"saveVisible"),let b=library.makeFunction(name:"placeWindow")
        else {throw CocoaError(.featureUnsupported)}
      update = try device.makeComputePipelineState(function:a)
      translate = try device.makeComputePipelineState(function:b)
    }
  }
  private let scene, background:MTLTexture
  private let covers:[CGRect]
  // Window-relative pieces which have not yet been observed without
  // occlusion. Cropped or covered pixels must not enter the window cache.
  private var missing=[CGRect]()
  private static func subtract(_ r:CGRect,_ cut:CGRect)->[CGRect] {
    let s=r.intersection(cut)
    if s.isNull || s.isEmpty {return [r]}
    var parts=[CGRect]()
    if s.minY>r.minY {parts.append(CGRect(x:r.minX,y:r.minY,width:r.width,height:s.minY-r.minY))}
    if s.maxY<r.maxY {parts.append(CGRect(x:r.minX,y:s.maxY,width:r.width,height:r.maxY-s.maxY))}
    if s.minX>r.minX {parts.append(CGRect(x:r.minX,y:s.minY,width:s.minX-r.minX,height:s.height))}
    if s.maxX<r.maxX {parts.append(CGRect(x:s.maxX,y:s.minY,width:r.maxX-s.maxX,height:s.height))}
    return parts
  }
  private func uncovered(_ r:CGRect)->[CGRect] {
    var result=[r]
    for c in covers {result=result.flatMap{ Self.subtract($0,c) }}
    return result
  }
  private var document:MTLTexture?
  private var lastBox:CGRect?
  private let homeBox:CGRect
  private let pipelines: Pipelines
  private var sourceID: UInt64?
  private var coverage:DragCoverage
  var refreshRate=60
  var shadowAlpha: Float=0.70
  var needsCatchUp:Bool {coverage.needsCatchUp}
  private(set) var displayedOrigin = CGPoint.zero
  private(set) var hasProjection = false
  init?(device: MTLDevice, width:Int, height:Int, home:CGRect, covers:[DragCover]=[],
        pipelines supplied:Pipelines?=nil) {
    guard width>0,height>0,width<=8192,height<=8192, let programs=supplied ?? Self.shared,
          programs.update.device.registryID==device.registryID,
          width*height<=10_000_000,home.width>=1,home.height>=1,
          home.width<=8192,home.height<=8192,home.width*home.height<=12_000_000,
          home.integral==home else {return nil}
    guard covers.count<=4,covers.allSatisfy({$0.valid}) else {return nil}
    let screen=CGRect(x:0,y:0,width:width,height:height)
    self.covers=covers.map { $0.rect(screen.size).integral.intersection(screen) }
      .filter{!$0.isNull && !$0.isEmpty}
    if !self.covers.isEmpty {missing=[CGRect(origin:.zero,size:home.size)]}
    pipelines=programs
    let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,
      width:width,height:height,mipmapped:false)
    desc.usage=[.shaderRead,.shaderWrite,.renderTarget]
    desc.storageMode = .private
    guard let rgb=device.makeTexture(descriptor:desc),let atlas=device.makeTexture(descriptor:desc)
      else {return nil}
    scene=rgb; background=atlas; homeBox=home
    coverage=DragCoverage(screen:CGSize(width:width,height:height),window:home.size)
  }
  private struct Params {
    var old, target:SIMD4<Float>
    var optics:SIMD4<Float>
    var front0=SIMD4<Float>.zero,front1=SIMD4<Float>.zero
    var front2=SIMD4<Float>.zero,front3=SIMD4<Float>.zero
  }
  private func encode(_ cmd:MTLCommandBuffer,_ pipeline:MTLComputePipelineState,
                      textures:[MTLTexture],_ params:Params)->Bool {
    guard let encoder=cmd.makeComputeCommandEncoder() else {return false}
    var p=params
    p.optics.w=Float(covers.count)
    for (i,r) in covers.enumerated() {
      let v=SIMD4<Float>(Float(r.minX),Float(r.minY),Float(r.maxX),Float(r.maxY))
      switch i {
      case 0:p.front0=v
      case 1:p.front1=v
      case 2:p.front2=v
      default:p.front3=v
      }
    }
    encoder.setComputePipelineState(pipeline)
    for (index,t) in textures.enumerated() { encoder.setTexture(t,index:index) }
    encoder.setBytes(&p,length:MemoryLayout<Params>.stride,index:0)
    encoder.dispatchThreads(MTLSize(width:scene.width,height:scene.height,depth:1),
                            threadsPerThreadgroup:MTLSize(width:16,height:8,depth:1))
    encoder.endEncoding()
    return true
  }
  func show(_ frame:CVPixelBuffer,id:UInt64,at box:CGRect,original:CVPixelBuffer,home:CGRect,
            wanted:CGPoint,output:MTLTexture,cmd:MTLCommandBuffer,rect:CGRect)->Bool {
    hasProjection=false
    guard let gpu=DesktopGPU.shared,output.width==scene.width,output.height==scene.height,
          output.pixelFormat == .bgra8Unorm,
          rect==CGRect(x:0,y:0,width:output.width,height:output.height),
          WindowPattern.fits(frame,rect.size), WindowPattern.fits(original,rect.size),
          DragBounds.visible(home,in:rect),DragBounds.visible(box,in:rect),
          box.integral==box,home==homeBox,box.size==home.size else {return false}
    func vector(_ r:CGRect)->SIMD4<Float> {
      SIMD4(Float(r.minX),Float(r.minY),Float(r.width),Float(r.height))
    }
    func copyVisible(_ r:CGRect)->Bool {
      if document==nil {
        let desc=MTLTextureDescriptor.texture2DDescriptor(pixelFormat:.bgra8Unorm,
          width:Int(home.width),height:Int(home.height),mipmapped:false)
        desc.storageMode = .private
        desc.usage = .shaderRead
        document=scene.device.makeTexture(descriptor:desc)
      }
      guard let document,let blit=cmd.makeBlitCommandEncoder() else {return false}
      defer {blit.endEncoding()}
      for part in uncovered(r.intersection(rect)) {
        guard !part.isEmpty else {continue}
        let local=part.offsetBy(dx:-r.minX,dy:-r.minY)
        blit.copy(from:scene,sourceSlice:0,sourceLevel:0,
          sourceOrigin:MTLOrigin(x:Int(part.minX),y:Int(part.minY),z:0),
          sourceSize:MTLSize(width:Int(part.width),height:Int(part.height),depth:1),
          to:document,destinationSlice:0,destinationLevel:0,
          destinationOrigin:MTLOrigin(x:Int(local.minX),y:Int(local.minY),z:0))
        if !missing.isEmpty {
          missing=missing.flatMap{Self.subtract($0,local)}
        }
      }
      return true
    }
    func save(_ image:CVPixelBuffer,_ r:CGRect,first:Bool)->Bool {
      let cropped = !rect.contains(r)
      // Only allocate when crossing the display edge. Save the last
      // complete scene before replacing it with a cropped picture.
      if covers.isEmpty,cropped,let lastBox,rect.contains(lastBox),!copyVisible(lastBox) {return false}
      let p=Params(old:vector(r),target:.zero,optics:SIMD4(first ? 1:0,Float(scene.width)/2816,shadowAlpha,0))
      guard gpu.draw(image,to:scene,in:rect,on:cmd),
        encode(cmd,pipelines.update,textures:[scene,background],p),
        (!cropped && covers.isEmpty) || copyVisible(r) else {return false}
      coverage.see(r)
      lastBox=r
      return true
    }
    if sourceID == nil && !save(original,home,first:true) {return false}
    if id != sourceID {
      guard save(frame,box,first:false) else {return false}
      sourceID=id
    }
    let target=coverage.target(wanted,current:box.origin,hz:refreshRate)
    // No extrapolation through an occluder. If moving the window would
    // require a pixel that has never been visible, show the real desktop.
    for area in missing {
      let result=area.offsetBy(dx:target.x,dy:target.y).intersection(rect)
      if !result.isEmpty && !uncovered(result).isEmpty {return false}
    }
    let p=Params(old:vector(box),target:vector(CGRect(origin:target,size:box.size)),
                 optics:SIMD4(0,Float(scene.width)/2816,shadowAlpha,0))
    guard encode(cmd,pipelines.translate,textures:[scene,background,output,document ?? scene],p)
    else {return false}
    displayedOrigin=target
    hasProjection=true
    return true
  }

  private static let shader="""
  #include <metal_stdlib>
  using namespace metal;
  struct Placement { float4 old, target, optics, front0, front1, front2, front3; };
  inline bool containsPixel(float2 pixel,float4 region) {
    return all(pixel>=region.xy) && all(pixel<region.zw);
  }
  inline bool inFront(float2 pixel,constant Placement& p) {
    return (p.optics.w>0.5 && containsPixel(pixel,p.front0)) ||
           (p.optics.w>1.5 && containsPixel(pixel,p.front1)) ||
           (p.optics.w>2.5 && containsPixel(pixel,p.front2)) ||
           (p.optics.w>3.5 && containsPixel(pixel,p.front3));
  }
  float outside(float2 p, float4 r) {
    float2 d=abs(p-r.xy-r.zw*0.5)-r.zw*0.5;
    return max(d.x,d.y);
  }
  float rounded(float2 p, float4 r, float radius) {
    float2 d=abs(p-r.xy-r.zw*0.5)-r.zw*0.5+radius;
    return length(max(0.0,d))+min(0.0,max(d.x,d.y))-radius;
  }
  // Approximate the integrated shadow profile of a window. In particular
  // the light falloff is asymmetric at the top and bottom of the border.
  float light(float2 pos,float4 box,float scale,float alpha) {
    if (alpha<=0.0f) return 1.0f;
    float2 offset=pos-box.xy-float2(0,32.5*scale);
    float2 z=clamp(min(offset,box.zw-offset)/(36.75*scale),-4.0,4.0);
    float2 cdf=0.5+0.5*tanh(0.79788456*z*(1+0.044715*z*z));
    return 1-alpha*cdf.x*cdf.y;
  }
  float patchClearance(float2 pos,float4 box,float scale) {
    float2 patch=float2(256,192)*scale;
    float2 center=(floor(pos/patch)+0.5)*patch;
    float2 clearance=abs(center-box.xy-0.5*box.zw)-0.5*(box.zw+patch);
    return max(clearance.x,clearance.y);
  }
  // Prefer a single exposure of a complete patch instead of splicing
  // together differently timed parts of a letter or a running counter.
  kernel void saveVisible(texture2d<half,access::read> scene [[texture(0)]],
       texture2d<half,access::read_write> atlas [[texture(1)]],
       constant Placement& p [[buffer(0)]],uint2 gid [[thread_position_in_grid]]) {
    float2 pos=float2(gid)+0.5;
    if (inFront(pos,p)) {
      // The panel itself comes from this instant's full desktop.
      // Never capture it in a reusable desktop or window patch.
      atlas.write(half4(0.0h),gid);
      return;
    }
    float d=outside(pos,p.old);
    if (d<2.0) {
      if (p.optics.x>0) atlas.write(half4(0.0h),gid);
      return;
    }
    float scale=clamp(p.optics.y,0.5,2.0);
    float whole=patchClearance(pos,p.old,scale);
    half confidence=whole>3 ? 1.0h : half(clamp((whole+max(256.0*scale,1.0))*0.001,0.01,0.9));
    if (p.optics.x==0 && confidence<atlas.read(gid).a) return;
    float shade=d>150.0*scale ? 1.0 : light(pos,p.old,scale,p.optics.z);
    atlas.write(half4(saturate(scene.read(gid).rgb/half(shade)),confidence),gid);
  }
  kernel void placeWindow(texture2d<half,access::read> scene [[texture(0)]],
       texture2d<half,access::read> atlas [[texture(1)]],
       texture2d<half,access::write> out [[texture(2)]],
       texture2d<half,access::read> document [[texture(3)]],
       constant Placement& p [[buffer(0)]],uint2 gid [[thread_position_in_grid]]) {
    float2 pos=float2(gid)+0.5, delta=p.target.xy-p.old.xy;
    if (all(delta==0.0) || inFront(pos,p)) {out.write(scene.read(gid),gid);return;}
    float scale=clamp(p.optics.y,0.5,2.0);
    float radius=min(31.0*scale,min(p.target.z,p.target.w)*0.15);
    float d=rounded(pos,p.target,radius);
    float origin=outside(pos,p.old);
    if (d>150*scale && origin>150*scale) {out.write(scene.read(gid),gid); return;}
    // Integer placement preserves the exact glyph and chroma samples.
    int2 src=int2(gid)-int2(delta);
    if (d<=2.0 || (outside(pos,p.target)<2.0 && atlas.read(gid).a==0.0h)) {
      if (all(src>=0) && all(src<int2(scene.get_width(),scene.get_height())) &&
          !inFront(float2(src)+0.5f,p)) {
        out.write(scene.read(uint2(src)),gid);
        return;
      }
      // No edge clamping. The CPU checked that all visible document
      // pixels here were seen in a real frame of this same gesture.
      if (outside(pos,p.target)<0.0) {
        out.write(document.read(uint2(int2(gid)-int2(p.target.xy))),gid);
        return;
      }
    }
    // Never replace a visible counter, cursor or text with an older sample.
    // The cache is strictly limited to the newly exposed area.
    float dark=light(pos,p.target,scale,p.optics.z);
    if (origin>=3.0) {
      float prior=light(pos,p.old,scale,p.optics.z);
      out.write(half4(saturate(scene.read(gid).rgb*half(dark/prior)),1.0h),gid);
      return;
    }
    half4 cached=atlas.read(gid);
    if (cached.a==0.0h) {out.write(scene.read(gid),gid);return;}
    half3 rgb=cached.rgb*half(dark);
    out.write(half4(saturate(rgb),1.0h),gid);
  }
  """
}
