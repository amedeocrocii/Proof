import AppKit
import ScreenCaptureKit

/// A frozen frame of every screen, taken just before the box overlay appears, so what you box
/// is exactly what you saw (menus, hovers and tooltips included). Proof's own windows are left out.
struct ScreenShot {
    let screen: NSScreen
    let frame: NSRect           // the screen's frame when it was captured
    let image: CGImage

    /// Pixels of `rect` (in the screen's own points, origin bottom-left).
    func crop(_ rect: NSRect) -> CGImage? {
        let sx = CGFloat(image.width) / frame.width
        let sy = CGFloat(image.height) / frame.height
        let px = CGRect(x: rect.minX * sx, y: (frame.height - rect.maxY) * sy, width: rect.width * sx, height: rect.height * sy)
            .integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard px.width >= 2, px.height >= 2 else { return nil }
        return image.cropping(to: px)
    }
}

/// A window on screen, front to back, for click-to-pick.
struct ScreenWindow {
    let frame: NSRect          // global Cocoa coordinates
    let app: String
    let title: String
}

@MainActor
enum ScreenCapture {
    nonisolated static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows macOS's prompt once; after that the switch lives in System Settings.
    @discardableResult
    nonisolated static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    nonisolated static func openPermissionSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    static func captureAll() async throws -> [ScreenShot] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        var shots: [ScreenShot] = []
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else { continue }
            let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            let config = SCStreamConfiguration()
            let scale = screen.backingScaleFactor
            config.width = Int(screen.frame.width * scale)
            config.height = Int(screen.frame.height * scale)
            config.showsCursor = false
            config.capturesAudio = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            shots.append(ScreenShot(screen: screen, frame: screen.frame, image: image))
        }
        return shots
    }

    /// Normal app windows, frontmost first (Proof's own excluded).
    static func windows() -> [ScreenWindow] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let primary = NSScreen.screens.first else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? pid_t) != me,
                  let b = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }),
                  b.width > 60, b.height > 40 else { return nil }
            let x = b.minX, y = b.minY, width = b.width, height = b.height
            let alpha = w[kCGWindowAlpha as String] as? CGFloat ?? 1
            guard alpha > 0.05 else { return nil }
            let frame = NSRect(x: x, y: primary.frame.height - y - height, width: width, height: height)
            return ScreenWindow(frame: frame, app: w[kCGWindowOwnerName as String] as? String ?? "",
                                title: w[kCGWindowName as String] as? String ?? "")
        }
    }

    /// Fits the long edge to what vision models read best (about 1,500 px), and encodes it:
    /// PNG keeps small text sharp; very large captures fall back to JPEG to stay under upload limits.
    nonisolated static func encode(_ image: CGImage, maxEdge: CGFloat = 1568) -> (data: Data, mediaType: String)? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let k = min(1, maxEdge / max(w, h))
        var img = image
        if k < 1, let ctx = CGContext(data: nil, width: Int(w * k), height: Int(h * k), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w * k, height: h * k))
            if let scaled = ctx.makeImage() { img = scaled }
        }
        let rep = NSBitmapImageRep(cgImage: img)
        if let png = rep.representation(using: .png, properties: [:]), png.count < 3_500_000 { return (png, "image/png") }
        if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) { return (jpg, "image/jpeg") }
        return nil
    }
}
