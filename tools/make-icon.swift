// Renders the placeholder app icon into App/Resources/Assets.xcassets/AppIcon.appiconset.
// Usage: swift tools/make-icon.swift [mac|ios]   (both when no argument is given)
//
// mac: the macOS icon grid (rounded body, transparent margin), 16…1024 px.
// ios: the same design full-bleed and opaque (no alpha channel — App Store requirement),
//      1024 px; iPadOS applies its own mask.
import AppKit
import ImageIO
import UniformTypeIdentifiers

let out = URL(fileURLWithPath: "App/Resources/Assets.xcassets/AppIcon.appiconset")

func render(_ px: Int, fullBleed: Bool = false) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    // macOS icon grid: 824/1024 body with ~185 corner radius.
    let inset = fullBleed ? 0 : s * 100 / 1024
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let radius = fullBleed ? 0 : s * 185 / 1024
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    NSGradient(colors: [NSColor(srgbRed: 0.10, green: 0.55, blue: 1.0, alpha: 1),
                        NSColor(srgbRed: 0.02, green: 0.30, blue: 0.80, alpha: 1)])!
        .draw(in: path, angle: -90)

    let para = NSMutableParagraphStyle()
    para.alignment = .center
    let pot = NSAttributedString(string: "🫖", attributes: [.font: NSFont.systemFont(ofSize: s * 0.40), .paragraphStyle: para])
    pot.draw(in: NSRect(x: rect.minX, y: rect.minY + rect.height * 0.30, width: rect.width, height: rect.height * 0.55))
    let code = NSAttributedString(string: "418", attributes: [
        .font: NSFont.monospacedSystemFont(ofSize: s * 0.17, weight: .bold),
        .foregroundColor: NSColor.white, .paragraphStyle: para,
    ])
    code.draw(in: NSRect(x: rect.minX, y: rect.minY + rect.height * 0.08, width: rect.width, height: rect.height * 0.25))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

/// The PNG redrawn into an RGB context without alpha (`noneSkipLast`) and written as RGB.
func opaque(_ png: Data) -> Data {
    let source = CGImageSourceCreateWithData(png as CFData, nil)!
    let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

let which = CommandLine.arguments.dropFirst().first
if which == nil || which == "mac" {
    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            try! render(size * scale).write(to: out.appendingPathComponent("icon_\(size)@\(scale)x.png"))
        }
    }
}
if which == nil || which == "ios" {
    try! opaque(render(1024, fullBleed: true)).write(to: out.appendingPathComponent("icon_ios_1024.png"))
}
print("ok")
