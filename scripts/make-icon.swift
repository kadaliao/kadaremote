// Draws the app icon: swift scripts/make-icon.swift <ios.png> <mac.iconset folder>
import AppKit

func draw(size: Int, rounded: Bool) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: rounded ? 4 : 3, hasAlpha: rounded,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: rounded ? 32 : 32)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    let inset = rounded ? s * 0.1 : 0, box = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2), u = box.width / 100
    if rounded { c.addPath(CGPath(roundedRect: box, cornerWidth: u * 22.5, cornerHeight: u * 22.5, transform: nil)); c.clip() }
    let space = CGColorSpaceCreateDeviceRGB()
    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: space, components: [r, g, b, a])! }
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [color(0.25, 0.52, 1), color(0.10, 0.24, 0.86)] as CFArray, locations: nil)!,
                         start: CGPoint(x: box.minX, y: box.maxY), end: CGPoint(x: box.maxX, y: box.minY), options: [])
    func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: box.minX + x * u, y: box.minY + (100 - y) * u) }
    // Screen and stand.
    c.setFillColor(color(1, 1, 1))
    c.addPath(CGPath(roundedRect: CGRect(x: box.minX + 17 * u, y: box.minY + 33 * u, width: 66 * u, height: 45 * u), cornerWidth: 7 * u, cornerHeight: 7 * u, transform: nil))
    c.addPath(CGPath(roundedRect: CGRect(x: box.minX + 36 * u, y: box.minY + 20 * u, width: 28 * u, height: 5.5 * u), cornerWidth: 2.7 * u, cornerHeight: 2.7 * u, transform: nil))
    c.addRect(CGRect(x: box.minX + 46 * u, y: box.minY + 23 * u, width: 8 * u, height: 12 * u))
    c.fillPath()
    // Pointer.
    c.setFillColor(color(0.13, 0.32, 0.93))
    let tip: [CGPoint] = [p(42, 31), p(42, 57), p(48.4, 51.4), p(52.4, 60.4), p(57, 58.3), p(53.1, 49.6), p(61.2, 49)]
    c.setStrokeColor(color(0.13, 0.32, 0.93)); c.setLineWidth(2.4 * u); c.setLineJoin(.round)
    c.addLines(between: tip); c.closePath(); c.drawPath(using: .fillStroke)
    return rep.representation(using: .png, properties: [:])!
}

let args = CommandLine.arguments
try draw(size: 1024, rounded: false).write(to: URL(fileURLWithPath: args[1]))
let set = URL(fileURLWithPath: args[2])
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
var images: [[String: String]] = []
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(base)@\(scale)x.png"
        try draw(size: base * scale, rounded: true).write(to: set.appending(path: name))
        images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(base)x\(base)"])
    }
}
try JSONSerialization.data(withJSONObject: ["images": images, "info": ["author": "xcode", "version": 1]], options: .prettyPrinted).write(to: set.appending(path: "Contents.json"))
