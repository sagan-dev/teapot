#if DEBUG
import AppKit

/// Debug builds only: `-TeapotSnapshot <name>` writes PNGs of the app's windows to the
/// container's tmp folder after `-TeapotSnapshotDelay` seconds (documentation screenshots
/// without screen-recording access), then quits.
@MainActor
enum DebugSnapshot {
    static func scheduleIfRequested() {
        let d = UserDefaults.standard
        guard let name = d.string(forKey: "TeapotSnapshot") else { return }
        let delay = d.double(forKey: "TeapotSnapshotDelay") > 0 ? d.double(forKey: "TeapotSnapshotDelay") : 6
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            var written = Set<URL>()
            let all = NSApp.windows + NSApp.windows.compactMap(\.attachedSheet)
            for (i, window) in all.enumerated() where window.isVisible && window.frame.width > 300 {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                // Areas drawn by window materials stay transparent: put the window background under them.
                let flat = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: flat)
                let full = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
                window.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    full.fill()
                }
                rep.draw(in: full, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
                let id = window.identifier?.rawValue.replacingOccurrences(of: "/", with: "_") ?? "\(i)"
                var url = URL.temporaryDirectory.appendingPathComponent("\(name)-\(id).png")
                if written.contains(url) { url = URL.temporaryDirectory.appendingPathComponent("\(name)-\(id)-\(i).png") }
                written.insert(url)
                try? flat.representation(using: .png, properties: [:])?.write(to: url)
                NSLog("Teapot snapshot: \(url.path)")
            }
            // A presented sheet can block terminate(_:); this is a debug-only screenshot run.
            exit(0)
        }
    }
}
#endif
