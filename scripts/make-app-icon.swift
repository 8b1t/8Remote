// Draws the 8Remote app icon and accent colour into an asset catalog.
// Usage: xcrun swift scripts/make-app-icon.swift apple/UI/Assets.xcassets
// The artwork is drawn on a 1024-point canvas: a white display outline on a stand, with a rounded
// "8" inside, on the brand blue. iOS gets the full-bleed square (the system rounds it); macOS gets
// the rounded plate with margins and a soft shadow.
import AppKit

let catalog = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "apple/UI/Assets.xcassets")
let accent = (red: 0.122, green: 0.369, blue: 1.0)

func color(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
    CGColor(srgbRed: r, green: g, blue: b, alpha: a)
}

func blueGradient() -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
               colors: [color(0.25, 0.49, 1.0), color(0.071, 0.212, 0.788)] as CFArray,
               locations: [0, 1])!
}

/// The white mark, centred on (512, 512) of a 1024 canvas.
func drawMark(_ context: CGContext) {
    context.setFillColor(color(1, 1, 1))
    context.setStrokeColor(color(1, 1, 1))
    // Display outline (CoreGraphics' y axis points up), with a faint glass fill.
    let screen = CGRect(x: 512 - 330, y: 512 - 160, width: 660, height: 450)
    let outline = CGPath(roundedRect: screen, cornerWidth: 78, cornerHeight: 78, transform: nil)
    context.setFillColor(color(1, 1, 1, 0.14))
    context.addPath(outline)
    context.fillPath()
    context.setFillColor(color(1, 1, 1))
    context.setLineWidth(56)
    context.addPath(outline)
    context.strokePath()
    // Stand: neck and foot.
    context.fill(CGRect(x: 512 - 34, y: screen.minY - 98, width: 68, height: 98))
    context.addPath(CGPath(roundedRect: CGRect(x: 512 - 160, y: screen.minY - 140, width: 320, height: 54),
                           cornerWidth: 27, cornerHeight: 27, transform: nil))
    context.fillPath()
    // The "8", centred in the screen by its drawn glyph bounds (CoreText, measured from the baseline).
    let size: CGFloat = 350
    let base = NSFont.systemFont(ofSize: size, weight: .heavy)
    let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    let text = NSAttributedString(string: "8", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(1, 1, 1),
    ])
    let line = CTLineCreateWithAttributedString(text)
    let glyph = CTLineGetImageBounds(line, context)
    context.textMatrix = .identity
    context.textPosition = CGPoint(x: screen.midX - glyph.width / 2 - glyph.minX,
                                   y: screen.midY - glyph.height / 2 - glyph.minY)
    CTLineDraw(line, context)
}

func render(pixels: Int, mac: Bool) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let alpha: CGImageAlphaInfo = mac ? .premultipliedLast : .noneSkipLast
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: alpha.rawValue)!
    context.interpolationQuality = .high
    context.setShouldAntialias(true)
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    if mac {
        // macOS icon grid: an 824-point plate centred on the 1024 canvas.
        let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
        let shape = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
        context.saveGState()
        // Shadow geometry is in device pixels and ignores the context's scale, so scale it here.
        context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 26 * scale, color: color(0, 0, 0, 0.32))
        context.addPath(shape)
        context.setFillColor(color(accent.red, accent.green, accent.blue))
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.drawLinearGradient(blueGradient(), start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
        context.translateBy(x: 512, y: 512)
        context.scaleBy(x: 824.0 / 1024, y: 824.0 / 1024)
        context.translateBy(x: -512, y: -512)
        drawMark(context)
        context.restoreGState()
    } else {
        context.drawLinearGradient(blueGradient(), start: CGPoint(x: 512, y: 1024), end: CGPoint(x: 512, y: 0), options: [])
        drawMark(context)
    }
    let image = context.makeImage()!
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
}

func write(_ data: Data, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}

let iconSet = catalog.appendingPathComponent("AppIcon.appiconset")
var images: [[String: String]] = []
try write(render(pixels: 1024, mac: false), iconSet.appendingPathComponent("icon-ios-1024.png"))
images.append(["filename": "icon-ios-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"])
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon-mac-\(points)@\(scale)x.png"
    try write(render(pixels: points * scale, mac: true), iconSet.appendingPathComponent(name))
    images.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
}

func json(_ object: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
}
let info = ["author": "xcode", "version": 1] as [String: Any]
try write(json(["info": info]), catalog.appendingPathComponent("Contents.json"))
try write(json(["images": images, "info": info]), iconSet.appendingPathComponent("Contents.json"))
let components = ["alpha": "1.000", "blue": String(format: "%.3f", accent.blue),
                  "green": String(format: "%.3f", accent.green), "red": String(format: "%.3f", accent.red)]
try write(json(["colors": [["color": ["color-space": "srgb", "components": components], "idiom": "universal"]],
                "info": info]),
          catalog.appendingPathComponent("AccentColor.colorset/Contents.json"))
print("wrote \(images.count) icon images and the accent colour to \(catalog.path)")
