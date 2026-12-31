import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Draws DualAudio's app icon and writes an .iconset folder; `iconutil -c icns` turns it into AppIcon.icns.
// build+run: swiftc -O tools/make-icon.swift -o "$TMPDIR/make-icon" && "$TMPDIR/make-icon" "$TMPDIR/AppIcon.iconset"
//            iconutil -c icns "$TMPDIR/AppIcon.iconset" -o DualAudio.app/Contents/Resources/AppIcon.icns
// The mark is the four bars of the panel's header, on the same blue.

let canvas = 1024.0
let body = 824.0                         // the macOS icon shape sits inside a 100 px margin

func render(size: Int) -> CGImage? {
    let scale = Double(size) / canvas
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.scaleBy(x: scale, y: scale)
    ctx.interpolationQuality = .high

    // The icon shape: a superellipse, which is what the system's rounded square really is
    let centre = CGPoint(x: canvas / 2, y: canvas / 2)
    let path = CGMutablePath()
    let n = 5.0
    for step in 0...720 {
        let t = Double(step) / 720 * 2 * Double.pi
        let c = cos(t), s = sin(t)
        let x = centre.x + body / 2 * (c < 0 ? -1 : 1) * pow(abs(c), 2 / n)
        let y = centre.y + body / 2 * (s < 0 ? -1 : 1) * pow(abs(s), 2 / n)
        if step == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()

    // Soft shadow under the shape
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0, alpha: 0.35))
    ctx.addPath(path)
    ctx.setFillColor(CGColor(red: 0.3, green: 0.3, blue: 0.9, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Background: blue at the top into indigo at the bottom
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(colorsSpace: space, colors: [
        CGColor(red: 0.30, green: 0.52, blue: 1.00, alpha: 1),
        CGColor(red: 0.33, green: 0.25, blue: 0.88, alpha: 1),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: centre.y + body / 2), end: CGPoint(x: 0, y: centre.y - body / 2), options: [])
    // A faint light from the top edge
    let sheen = CGGradient(colorsSpace: space, colors: [
        CGColor(gray: 1, alpha: 0.22), CGColor(gray: 1, alpha: 0),
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: centre.y + body / 2),
                           end: CGPoint(x: 0, y: centre.y + body / 6), options: [])
    ctx.restoreGState()

    // The bars
    let heights: [Double] = [230, 400, 540, 400, 230]
    let width = 62.0, gap = 38.0
    let total = Double(heights.count) * width + Double(heights.count - 1) * gap
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 14, color: CGColor(gray: 0, alpha: 0.28))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    for (i, h) in heights.enumerated() {
        let x = centre.x - total / 2 + Double(i) * (width + gap)
        let rect = CGRect(x: x, y: centre.y - h / 2, width: width, height: h)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: width / 2, cornerHeight: width / 2, transform: nil))
        ctx.fillPath()
    }
    ctx.restoreGState()
    return ctx.makeImage()
}

func write(_ image: CGImage, to path: String) {
    guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

let folder = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
// name, pixel size
let files: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, size) in files {
    if let image = render(size: size) { write(image, to: "\(folder)/\(name).png") }
}
print("wrote \(files.count) images to \(folder)")
