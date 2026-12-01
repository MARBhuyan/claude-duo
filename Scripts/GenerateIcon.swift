import AppKit
import Foundation
let image = NSImage(size: NSSize(width: 512, height: 512))
image.lockFocus()
let box = NSBezierPath(roundedRect: NSRect(x: 22, y: 22, width: 468, height: 468), xRadius: 112, yRadius: 112)
NSGradient(starting: NSColor(red: 0.07, green: 0.55, blue: 0.62, alpha: 1), ending: NSColor(red: 0.12, green: 0.34, blue: 0.66, alpha: 1))!.draw(in: box, angle: -45)
for (x, alpha) in [(112.0, 0.95), (218.0, 0.65)] {
    NSColor.white.withAlphaComponent(alpha).setStroke()
    let ring = NSBezierPath(ovalIn: NSRect(x: x, y: 166, width: 182, height: 182)); ring.lineWidth = 32; ring.stroke()
}
image.unlockFocus()
let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
func be(_ n: UInt32) -> Data { var value = n.bigEndian; return withUnsafeBytes(of: &value) { Data($0) } }
var chunk = Data("ic09".utf8); chunk.append(be(UInt32(png.count + 8))); chunk.append(png)
var icns = Data("icns".utf8); icns.append(be(UInt32(chunk.count + 8))); icns.append(chunk)
try icns.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
