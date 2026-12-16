// Renders the placeholder app icon into App/Resources/Assets.xcassets/AppIcon.appiconset.
// Usage: swift tools/make-icon.swift
import AppKit

let out = URL(fileURLWithPath: "App/Resources/Assets.xcassets/AppIcon.appiconset")

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    // macOS icon grid: 824/1024 body with ~185 corner radius.
    let inset = s * 100 / 1024
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 185 / 1024, yRadius: s * 185 / 1024)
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

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        try! render(size * scale).write(to: out.appendingPathComponent("icon_\(size)@\(scale)x.png"))
    }
}
print("ok")
