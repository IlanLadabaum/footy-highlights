// Renders design/AppIcon.svg into every macOS app icon size in the asset catalog.
//   swift scripts/render-icon.swift
// Uses WebKit (the same engine as Safari) so the curved text and system font render exactly as designed.
import AppKit
import WebKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let svgURL = root.appendingPathComponent("design/AppIcon.svg")
let outDir = root.appendingPathComponent("FootyHighlights/Resources/Assets.xcassets/AppIcon.appiconset")
// (point size, scale) pairs macOS uses.
let sizes: [(Int, Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]

@MainActor
final class Renderer: NSObject, WKNavigationDelegate {
    let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 1024))
    var pending = sizes

    func start() throws {
        let svg = try String(contentsOf: svgURL, encoding: .utf8)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        let html = "<html><body style='margin:0;background:transparent'>\(svg)</body></html>"
        webView.loadHTMLString(html, baseURL: nil)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))  // let fonts settle
            await renderAll()
        }
    }

    func renderAll() async {
        var images: [[String: String]] = []
        for (points, scale) in sizes {
            let pixels = points * scale
            let config = WKSnapshotConfiguration()
            config.rect = NSRect(x: 0, y: 0, width: 1024, height: 1024)
            config.snapshotWidth = NSNumber(value: pixels)
            guard let image = try? await webView.takeSnapshot(configuration: config),
                let png = pngData(image, pixels: pixels)
            else {
                print("Failed at \(pixels)px")
                exit(1)
            }
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            try? png.write(to: outDir.appendingPathComponent(name))
            images.append([
                "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)", "filename": name,
            ])
        }
        let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
        let json = try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
        try! json.write(to: outDir.appendingPathComponent("Contents.json"))
        print("Wrote \(images.count) icon sizes to \(outDir.path)")
        exit(0)
    }

    /// Exact pixel size, keeping transparency.
    func pngData(_ image: NSImage, pixels: Int) -> Data? {
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let renderer = Renderer()
    do { try renderer.start() } catch {
        print("Couldn't read \(svgURL.path): \(error)")
        exit(1)
    }
    objc_setAssociatedObject(app, "renderer", renderer, .OBJC_ASSOCIATION_RETAIN)
    app.run()
}
