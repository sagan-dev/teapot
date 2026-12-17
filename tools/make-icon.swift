#!/usr/bin/env swift
// Builds every app icon from the artwork in design/icon-source.png.
//
//   swift tools/make-icon.swift            # macOS sizes + iOS 1024 into AppIcon.appiconset
//   swift tools/make-icon.swift site DIR   # web sizes (favicon, touch icon, logo) into DIR
//
// macOS: the artwork is clipped to the macOS squircle (824 px body on a 1024 px canvas, 100 px
// margin) with a soft drop shadow, as in Apple's macOS icon grid. iOS: full-bleed and opaque
// (the system applies the mask). Web: opaque squircle on a transparent canvas, no shadow.
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let sourceURL = root.appendingPathComponent("design/icon-source.png")
let iconSet = root.appendingPathComponent("App/Resources/Assets.xcassets/AppIcon.appiconset")

guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fatalError("Missing \(sourceURL.path)")
}

func context(_ size: Int, opaque: Bool) -> CGContext {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: opaque ? CGImageAlphaInfo.noneSkipLast.rawValue
                                           : CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    return ctx
}

/// Continuous-corner rounded rect close to Apple's squircle (radius ≈ 22.37 % of the side).
func squircle(_ rect: CGRect) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: rect.width * 0.2237, cornerHeight: rect.width * 0.2237, transform: nil)
}

func write(_ image: CGImage, _ url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "write failed: \(url.path)")
}

/// Full-bleed opaque square (iOS).
func fullBleed(_ size: Int) -> CGImage {
    let ctx = context(size, opaque: true)
    ctx.draw(artwork, in: CGRect(x: 0, y: 0, width: size, height: size))
    return ctx.makeImage()!
}

/// macOS grid: 824/1024 body, optional shadow, transparent margin.
func macIcon(_ size: Int, shadow: Bool) -> CGImage {
    let s = CGFloat(size)
    let ctx = context(size, opaque: false)
    let inset = s * 100 / 1024
    let body = CGRect(x: inset, y: inset + (shadow ? s * 10 / 1024 : 0), width: s - 2 * inset, height: s - 2 * inset)
    if shadow {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 10 / 1024), blur: s * 28 / 1024,
                      color: NSColor.black.withAlphaComponent(0.35).cgColor)
        ctx.addPath(squircle(body))
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.saveGState()
    ctx.addPath(squircle(body))
    ctx.clip()
    ctx.draw(artwork, in: body)
    ctx.restoreGState()
    return ctx.makeImage()!
}

/// Web: squircle filling the canvas (small sizes need every pixel).
func webIcon(_ size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = context(size, opaque: false)
    let body = CGRect(x: 0, y: 0, width: s, height: s)
    ctx.addPath(squircle(body))
    ctx.clip()
    ctx.draw(artwork, in: body)
    return ctx.makeImage()!
}

let args = CommandLine.arguments.dropFirst()
if args.first == "site", let dir = args.dropFirst().first {
    let out = URL(fileURLWithPath: dir)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    write(webIcon(32), out.appendingPathComponent("favicon-32.png"))
    write(webIcon(192), out.appendingPathComponent("icon-192.png"))
    write(webIcon(512), out.appendingPathComponent("icon-512.png"))
    write(fullBleed(180), out.appendingPathComponent("apple-touch-icon.png"))
    print("web icons → \(out.path)")
} else {
    for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
        let px = points * scale
        // Tiny sizes: no shadow, it only muddies the edge.
        write(macIcon(px, shadow: px >= 64), iconSet.appendingPathComponent("icon_\(points)@\(scale)x.png"))
    }
    write(fullBleed(1024), iconSet.appendingPathComponent("icon_ios_1024.png"))
    print("app icons → \(iconSet.path)")
}
