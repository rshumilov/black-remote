import AppKit

// Render the Dock icon at each native iconset size, including non-Retina.
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
  for factor in [1, 2] {
    let size = points * factor
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    let g = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = g
    let context = g.cgContext
    context.scaleBy(x: Double(size) / 1024, y: Double(size) / 1024)
    let panel = NSBezierPath(
      roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 192, yRadius: 192)
    NSGradient(starting: NSColor(white: 0.04, alpha: 1), ending: NSColor(white: 0.19, alpha: 1))!
      .draw(in: panel, angle: 90)
    let monitor = NSBezierPath(
      roundedRect: NSRect(x: 238, y: 344, width: 548, height: 362), xRadius: 46, yRadius: 46)
    NSColor(white: 0.97, alpha: 1).setStroke()
    monitor.lineWidth = 46
    monitor.stroke()
    let stem = NSBezierPath()
    stem.move(to: NSPoint(x: 512, y: 324))
    stem.line(to: NSPoint(x: 512, y: 258))
    stem.move(to: NSPoint(x: 422, y: 258))
    stem.line(to: NSPoint(x: 602, y: 258))
    stem.lineCapStyle = .round
    stem.lineWidth = 44
    stem.stroke()
    let cursor = NSBezierPath()
    let pts = [
      CGPoint(x: 545, y: 552), CGPoint(x: 650, y: 248), CGPoint(x: 696, y: 342),
      CGPoint(x: 790, y: 244), CGPoint(x: 847, y: 302), CGPoint(x: 749, y: 400),
      CGPoint(x: 845, y: 446),
    ]
    cursor.move(to: pts[0])
    for p in pts.dropFirst() { cursor.line(to: p) }
    cursor.close()
    NSColor(white: 0.085, alpha: 1).setStroke()
    cursor.lineJoinStyle = .round
    cursor.lineWidth = 44
    cursor.stroke()
    NSColor(srgbRed: 0.48, green: 0.81, blue: 1, alpha: 1).setFill()
    cursor.fill()
    NSGraphicsContext.restoreGraphicsState()
    let name = "icon_\(points)x\(points)" + (factor == 2 ? "@2x" : "") + ".png"
    try bitmap.representation(using: .png, properties: [:])!.write(
      to: out.appendingPathComponent(name))
  }
}
