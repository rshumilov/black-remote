import AppKit
import Metal
import QuartzCore
import CoreVideo

/// A real frame underneath the Metal surface while AppKit attaches its drawable
/// in the new Space. Its pixels never go to the light helper or to disk.
final class FirstFrame: NSView {
  private let backing = CALayer()
  init(_ image: CGImage, below surface: Surface, scale: CGFloat) {
    super.init(frame: surface.frame)
    autoresizingMask = [.width, .height]
    setAccessibilityElement(false)
    backing.contents = image
    backing.contentsGravity = .resize
    backing.contentsScale = scale
    backing.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
    layer = backing
    wantsLayer = true
    surface.superview?.addSubview(self, positioned: .below, relativeTo: surface)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  func discard() {
    backing.contents = nil
    removeFromSuperview()
  }
}

// Set Space membership before the very first orderFront. A transient panel
// stays attached to its original Space during the native fullscreen slide,
// even if its flags change later. Never move or resize the revealed picture.
private final class OpeningPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
  override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
}

// Only the client sees the first desktop image. Reveal it on the selected
// desktop while the helper is still drawing the light above it. The real
// Space keeps its normal activation and presentation acknowledgements.
final class OpeningReveal {
  private var panel:NSPanel?
  private var picture:CALayer?
  private var video:OpeningVideo?
  private var screenID:CGDirectDisplayID?
  private var observer:NSObjectProtocol?
  private static let feather:CGImage? = {
    // A smooth, stationary alpha ramp. Only its transform is animated,
    // so the document is never scaled, resampled or blurred by the reveal.
    let n=768
    let cs=CGColorSpaceCreateDeviceRGB()
    guard let c=CGContext(data:nil,width:n,height:n,bitsPerComponent:8,bytesPerRow:0,
            space:cs,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return nil}
    var locations=[CGFloat](), colors=[CGColor]()
    for i in 0...32 {
      let u=CGFloat(i)/32
      locations.append(0.66+0.34*u)
      colors.append(CGColor(red:1,green:1,blue:1,alpha:1-u*u*(3-2*u)))
    }
    guard let field=CGGradient(colorsSpace:cs,colors:colors as CFArray,locations:locations) else {return nil}
    let p=CGPoint(x:n/2,y:n/2)
    c.drawRadialGradient(field,startCenter:p,startRadius:0,endCenter:p,endRadius:CGFloat(n/2-2),
                         options:[.drawsBeforeStartLocation,.drawsAfterEndLocation])
    return c.makeImage()
  }()
  static func warm() {_ = feather}

  func show(_ image:CGImage,on screen:NSScreen,moment:PassageMoment,
            visible:@escaping ()->Void) {
    guard panel==nil,let maskImage=Self.feather else {return}
    let frame=screen.frame, s=screen.safeAreaInsets
    let body=CGRect(x:s.left,y:s.bottom,width:frame.width-s.left-s.right,
                    height:frame.height-s.top-s.bottom)
    guard body.width>1,body.height>1 else {return}
    let w=OpeningPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],
                  backing:.buffered,defer:false)
    w.animationBehavior = .none
    w.isReleasedWhenClosed=false
    w.isRestorable=false
    w.isExcludedFromWindowsMenu=true
    w.ignoresMouseEvents=true
    w.hidesOnDeactivate=false
    w.hasShadow=false
    w.isOpaque=false
    w.backgroundColor = .clear
    // Immediately below the light strip drawn by Curtain in LightApp.
    w.level = NSWindow.Level(rawValue:Int(CGWindowLevelForKey(.screenSaverWindow))-2)
    w.collectionBehavior=[.canJoinAllApplications,.canJoinAllSpaces,.stationary,
                          .ignoresCycle,.fullScreenAuxiliary]
    w.setFrame(frame,display:false)
    let view=NSView(frame:CGRect(origin:.zero,size:frame.size))
    view.setAccessibilityElement(false)
    let root=CALayer()
    root.isGeometryFlipped=false
    root.masksToBounds=true
    root.contentsScale=screen.backingScaleFactor
    view.layer=root
    view.wantsLayer=true
    w.contentView=view
    let content=CALayer()
    content.contents=image
    content.frame=body
    content.contentsGravity = .resize
    content.contentsScale=screen.backingScaleFactor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    root.addSublayer(content)
    let begin=CACurrentMediaTime()
    if moment.reduced || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let fade=CABasicAnimation(keyPath:"opacity")
      fade.duration=0.075
      fade.fromValue=0
      fade.toValue=1
      content.add(fade,forKey:"dissolve")
    } else {
      // Match PassageGPU's top-left UV convention, its two axis weights
      // and the real click coordinate, even on a secondary display.
      let x=CGFloat(moment.origin.x)*frame.width
      let y=(1-CGFloat(moment.origin.y))*frame.height
      let farX=max(x,frame.width-x)*0.89,farY=max(y,frame.height-y)*1.095
      let span=hypot(farX,farY)/0.649
      let mask=CALayer()
      mask.contents=maskImage
      mask.bounds=CGRect(x:0,y:0,width:2*span/0.89,height:2*span/1.095)
      mask.position=CGPoint(x:x-body.minX,y:y-body.minY)
      content.mask=mask
      // Predict the remaining part of the already running sweep. The
      // image can become available at any point, even after a long wait.
      // No display, input or networking path waits for this animation.
      var wave=moment
      wave.advance(to:begin)
      let initial=wave.distance
      var radii=[0.001], times=[0.0]
      for i in 1...144 {
        let elapsed=Double(i)/120.0
        wave.advance(to:begin+elapsed)
        let p=min(1,max(0,(wave.distance-initial)/max(0.000001,1-initial)))
        let front=p*(1.72-0.72*p)
        radii.append(max(0.001,min(wave.distance,front)))
        times.append(elapsed)
        if wave.atEdge {break}
      }
      radii[radii.count-1]=1
      let duration=times.last!
      let spread=CAKeyframeAnimation(keyPath:"transform.scale")
      spread.values=radii
      spread.keyTimes=times.map{NSNumber(value:$0/duration)}
      spread.duration=max(1.0/60,duration-0.017)
      spread.calculationMode = .linear
      mask.add(spread,forKey:"opening")
    }
    self.panel=w
    self.picture=content
    self.screenID=Waves.number(screen)
    self.video=OpeningVideo(over:content,width:image.width,height:image.height,visible:visible)
    w.orderFrontRegardless()
    CATransaction.commit()
    observer=NSWorkspace.shared.notificationCenter.addObserver(
      forName:NSWorkspace.didActivateApplicationNotification,object:nil,queue:.main
    ) { [weak self] note in
      guard let app=note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.processIdentifier != getpid() else {return}
      self?.hide()
    }
  }
  var live:Bool {
    guard let panel,panel.isVisible,let screen=panel.screen,screenID==Waves.number(screen),
          screen.frame==panel.frame else {return false}
    return video?.live == true
  }
  func readyToLeave(at id:UInt64)->Bool {
    guard live,let video else{return true}
    return video.finish(at:id)
  }
  func show(_ buffer:CVPixelBuffer,id:UInt64) {
    guard panel != nil else {return}
    guard let panel,let screen=panel.screen,
          screenID==Waves.number(screen),screen.frame==panel.frame else {hide();return}
    video?.offer(buffer,id:id)
  }
  func hide() {
    if let observer {NSWorkspace.shared.notificationCenter.removeObserver(observer);self.observer=nil}
    guard let panel else {return}
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    panel.orderOut(nil)
    video?.stop()
    video=nil
    screenID=nil
    picture?.mask=nil
    picture?.contents=nil
    picture?.removeFromSuperlayer()
    picture=nil
    self.panel=nil
    CATransaction.commit()
  }
  deinit { hide() }
}

// The stationary layer stays live while AppKit moves the main window
// into its Space. Only the primary surface reports presentation receipts.
// The same NV12 source and shader drive both surfaces. During a burst
// only the most recent decoded image can occupy the next drawable.
private final class OpeningVideo {
  private let metal=CAMetalLayer()
  private let source=DrawableSource("opening")
  private let gpu:DesktopGPU
  private let queue:MTLCommandQueue
  private var pending:(CVPixelBuffer,UInt64)?
  private var stopped=false,finishing=false
  private var submitted:UInt64=0
  var live:Bool {!stopped && firstPresentation == nil && submitted>0}
  func finish(at id:UInt64)->Bool {
    // Latch once. The primary can then catch this exact frame even when
    // the decoder is continuously producing new images.
    finishing=true
    pending=nil
    return id>=submitted
  }
  private var firstPresentation:(()->Void)?

  init?(over picture:CALayer,width:Int,height:Int,visible:@escaping ()->Void) {
    guard let gpu=DesktopGPU.shared, let queue=gpu.device.makeCommandQueue() else {return nil}
    self.gpu=gpu
    self.queue=queue
    firstPresentation=visible
    metal.frame=picture.bounds
    metal.device=gpu.device
    metal.contentsScale=picture.contentsScale
    metal.pixelFormat = .bgra8Unorm
    metal.colorspace=CGColorSpace(name:CGColorSpace.sRGB)
    metal.maximumDrawableCount=2
    metal.drawableSize=CGSize(width:width,height:height)
    metal.displaySyncEnabled=true
    metal.isOpaque=false
    metal.backgroundColor=NSColor.clear.cgColor
    picture.addSublayer(metal)
  }
  func offer(_ buffer:CVPixelBuffer,id:UInt64) {
    guard !stopped,!finishing,id>submitted,id >= (pending?.1 ?? 0) else {return}
    pending=(buffer,id)
    render()
  }
  private func render() {
    guard !stopped,!source.waiting,pending != nil else {return}
    source.request(metal) { [weak self] output in
      guard let self, !self.stopped,!self.finishing,let output,let (image,id)=self.pending,
            let cmd=self.queue.makeCommandBuffer() else {return}
      self.pending=nil
      let size=CGSize(width:CVPixelBufferGetWidth(image),height:CVPixelBufferGetHeight(image))
      let box=CGRect(x:0,y:0,width:output.texture.width,height:output.texture.height)
      let r=abs(size.width/size.height/(box.width/box.height)-1)<0.003 ? box:Desktop.fit(size,inside:box)
      guard self.gpu.draw(image,to:output.texture,in:r,on:cmd) else {return}
      self.submitted=id
      if self.firstPresentation != nil {
        output.addPresentedHandler { [weak self] shown in
          guard shown.presentedTime>0 else {return}
          DispatchQueue.main.async {
            guard let self,!self.stopped,let first=self.firstPresentation else {return}
            self.firstPresentation=nil
            first()
          }
        }
      }
      cmd.present(output)
      cmd.commit()
    }
  }
  func stop() {
    stopped=true
    firstPresentation=nil
    pending=nil
    metal.removeFromSuperlayer()
  }
}
