// SPDX-License-Identifier: GPL-3.0-or-later
// Generates AppIcon.icns — brutalist / minimalist: a hard sleeve (square) with a
// blurred record (circle) emerging from it, on a flat concrete-dark tile.
import AppKit
import CoreImage

func blurredOrb(canvas s: CGFloat, diameter: CGFloat, center: NSPoint,
                blur: CGFloat, colors: [NSColor]) -> NSImage {
    let px = Int(s)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: s, height: s)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: center.x - diameter/2, y: center.y - diameter/2, width: diameter, height: diameter)
    NSBezierPath(ovalIn: r).addClip()
    NSGradient(colors: colors)!.draw(in: r, angle: -55)
    NSGraphicsContext.restoreGraphicsState()
    let ci = CIImage(bitmapImageRep: rep)!           // extent is exactly s×s
    let blurred = ci.clampedToExtent()
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur])
        .cropped(to: CGRect(x: 0, y: 0, width: s, height: s))
    let out = NSImage(size: NSSize(width: s, height: s))
    out.addRepresentation(NSCIImageRep(ciImage: blurred))
    return out
}

func drawIcon(_ pxInt: Int) -> Data {
    let s = CGFloat(pxInt)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()

    // tile mask
    let inset = s * 0.06
    let tile = NSRect(x: inset, y: inset, width: s - 2*inset, height: s - 2*inset)
    NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.2235, yRadius: tile.width * 0.2235).addClip()

    // flat concrete-dark background
    NSColor(srgbRed: 0.078, green: 0.078, blue: 0.090, alpha: 1).setFill()
    tile.fill()

    // blurred record (circle), centered, glowing behind the sleeve frame
    let orb = blurredOrb(canvas: s, diameter: s * 0.56, center: NSPoint(x: s * 0.5, y: s * 0.5),
                         blur: s * 0.05,
                         colors: [NSColor(srgbRed: 0.55, green: 0.36, blue: 0.96, alpha: 1),
                                  NSColor(srgbRed: 0.96, green: 0.27, blue: 0.55, alpha: 1)])
    orb.draw(in: NSRect(x: 0, y: 0, width: s, height: s))

    // hard sleeve (square outline), brutalist heavy stroke, centered
    let sq = NSRect(x: s * 0.30, y: s * 0.30, width: s * 0.40, height: s * 0.40)
    let p = NSBezierPath(rect: sq)
    p.lineWidth = s * 0.042
    NSColor(white: 0.96, alpha: 1).setStroke()
    p.stroke()

    img.unlockFocus()
    return NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
}

let set = "/tmp/AppIcon.iconset"
try? FileManager.default.removeItem(atPath: set)
try? FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for (name, px) in [("icon_16x16",16),("icon_16x16@2x",32),("icon_32x32",32),("icon_32x32@2x",64),
                   ("icon_128x128",128),("icon_128x128@2x",256),("icon_256x256",256),
                   ("icon_256x256@2x",512),("icon_512x512",512),("icon_512x512@2x",1024)] {
    try! drawIcon(px).write(to: URL(fileURLWithPath: "\(set)/\(name).png"))
}
print("ok")
