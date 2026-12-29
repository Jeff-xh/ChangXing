import AppKit
let folder = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
for pixels in [16,32,64,128,256,512,1024] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let s = CGFloat(pixels)
    let rect = NSRect(x: s*0.05, y: s*0.05, width: s*0.9, height: s*0.9)
    let path = NSBezierPath(roundedRect: rect, xRadius: s*0.22, yRadius: s*0.22)
    NSColor(calibratedRed: 0.13, green: 0.18, blue: 0.25, alpha: 1).setFill()
    path.fill()
    let sun = NSBezierPath(ovalIn: NSRect(x: s*0.35,y:s*0.35,width:s*0.3,height:s*0.3))
    NSColor(calibratedRed: 1, green: 0.7, blue: 0.27, alpha: 1).setFill()
    sun.fill()
    let rays = NSBezierPath()
    rays.lineWidth = s*0.045
    rays.lineCapStyle = .round
    for i in 0..<8 {
        let angle = CGFloat(i) * .pi / 4
        rays.move(to: NSPoint(x:s*0.5+cos(angle)*s*0.235, y:s*0.5+sin(angle)*s*0.235))
        rays.line(to: NSPoint(x:s*0.5+cos(angle)*s*0.31, y:s*0.5+sin(angle)*s*0.31))
    }
    NSColor(calibratedRed: 1, green: 0.7, blue: 0.27, alpha: 1).setStroke()
    rays.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let png = bitmap.representation(using: .png, properties: [:])!
    let names: [String]
    switch pixels {
    case 16: names=["icon_16x16.png"]
    case 32: names=["icon_16x16@2x.png","icon_32x32.png"]
    case 64: names=["icon_32x32@2x.png"]
    case 128: names=["icon_128x128.png"]
    case 256: names=["icon_128x128@2x.png","icon_256x256.png"]
    case 512: names=["icon_256x256@2x.png","icon_512x512.png"]
    default: names=["icon_512x512@2x.png"]
    }
    for name in names { try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name)) }
}
