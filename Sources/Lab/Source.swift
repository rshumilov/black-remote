import AppKit
import CoreVideo

func testFrame(_ width: Int, _ height: Int, _ step: Int) -> CVPixelBuffer {
  var p: CVPixelBuffer?
  let attrs: [CFString: Any] = [
    kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
    kCVPixelBufferMetalCompatibilityKey: true,
  ]
  precondition(
    CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &p)
      == 0)
  let b = p!
  CVPixelBufferLockBaseAddress(b, [])
  defer { CVPixelBufferUnlockBaseAddress(b, []) }
  let c = CGContext(
    data: CVPixelBufferGetBaseAddress(b), width: width, height: height, bitsPerComponent: 8,
    bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
      | CGBitmapInfo.byteOrder32Little.rawValue)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
  defer { NSGraphicsContext.restoreGraphicsState() }
  c.setFillColor(CGColor(gray: 0.96, alpha: 1))
  c.fill(CGRect(x: 0, y: 0, width: width, height: height))
  let lines = [
    "Black Remote     0123456789     —     English", "Київ   Ґґ   Єє   Іі   Її   Українська",
    "Рабочий стол     Ёё   Ыы   Ъъ   Ээ",
  ]
  for y in stride(from: 44, to: height - 20, by: 52) {
    for x in stride(from: 42, to: width - 300, by: 705) {
      let s = lines[(y / 52 + x / 705) % 3] as NSString
      s.draw(
        at: CGPoint(x: x, y: y),
        withAttributes: [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black])
    }
  }
  c.setFillColor(CGColor(red: 0.04, green: 0.24, blue: 0.76, alpha: 1))
  c.fill(CGRect(x: width / 4 + step * 32, y: height / 4, width: width / 3, height: height / 2))
  c.setStrokeColor(CGColor(gray: 0.1, alpha: 1))
  c.setLineWidth(8)
  c.stroke(CGRect(x: 4, y: 4, width: width - 8, height: height - 8))
  return b
}
