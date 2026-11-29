import AppKit

/// What you boxed: the frozen screen it's on, the box in that screen's points, and the window under it.
struct LookSelection {
    let shot: ScreenShot
    let rect: NSRect            // local to the screen, origin bottom-left
    let window: ScreenWindow?

    var globalRect: NSRect { rect.offsetBy(dx: shot.frame.minX, dy: shot.frame.minY) }
}

/// Full-screen overlay on every display, showing the frozen frame dimmed. Drag a box, click a
/// window to take all of it, Return for the whole screen, Esc (or right-click) to cancel.
@MainActor
final class LookOverlay {
    private var windows: [OverlayWindow] = []
    private var finish: ((LookSelection?) -> Void)?

    func run(_ shots: [ScreenShot], windows found: [ScreenWindow], finish: @escaping (LookSelection?) -> Void) {
        close()
        self.finish = finish
        let mouse = NSEvent.mouseLocation
        for shot in shots {
            let w = OverlayWindow(screen: shot.screen)
            let view = OverlayView(shot: shot, windows: found)
            view.showsHint = shot.frame.contains(mouse)
            view.onDone = { [weak self] sel in self?.complete(sel) }
            w.contentView = view
            w.alphaValue = 0
            w.makeKeyAndOrderFront(nil)
            if shot.frame.contains(mouse) { w.makeFirstResponder(view) }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                w.animator().alphaValue = 1
            }
            windows.append(w)
        }
        windows.first { $0.screen?.frame.contains(mouse) == true }?.makeKey()
        NSCursor.crosshair.set()
    }

    private func complete(_ sel: LookSelection?) {
        let f = finish
        finish = nil
        close()
        f?(sel)
    }

    func close() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        NSCursor.arrow.set()
    }
}

private final class OverlayWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = .screenSaver
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class OverlayView: NSView {
    let shot: ScreenShot
    /// Windows on this screen, in local points, frontmost first.
    private let windows: [(rect: NSRect, info: ScreenWindow)]
    var onDone: ((LookSelection?) -> Void)?
    var showsHint = true

    private var hover: Int?
    private var start: NSPoint?
    private var drag: NSRect?
    private var tracking: NSTrackingArea?

    init(shot: ScreenShot, windows all: [ScreenWindow]) {
        self.shot = shot
        let origin = shot.frame.origin
        let bounds = NSRect(origin: .zero, size: shot.frame.size)
        windows = all.compactMap { w in
            let local = w.frame.offsetBy(dx: -origin.x, dy: -origin.y).intersection(bounds)
            return local.width > 60 && local.height > 40 ? (local, w) : nil
        }
        super.init(frame: bounds)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(t)
        tracking = t
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var target: NSRect? {
        if let drag { return drag }
        if let hover { return windows[hover].rect }
        return nil
    }

    // MARK: Mouse and keys

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let h = windows.firstIndex { $0.rect.contains(p) }
        if h != hover { hover = h; needsDisplay = true }
        if !showsHint { showsHint = true; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        drag = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        var p = convert(event.locationInWindow, from: nil)
        p.x = max(0, min(bounds.maxX, p.x))
        p.y = max(0, min(bounds.maxY, p.y))
        let r = NSRect(x: min(start.x, p.x), y: min(start.y, p.y), width: abs(p.x - start.x), height: abs(p.y - start.y))
        drag = r.width > 3 || r.height > 3 ? r : nil
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        if let d = drag, d.width >= 10, d.height >= 10 {
            done(d.integral, window: windowUnder(NSPoint(x: d.midX, y: d.midY)))
        } else if let hover {
            done(windows[hover].rect.integral, window: windows[hover].info)
        } else {
            drag = nil
            needsDisplay = true
        }
    }

    override func rightMouseDown(with event: NSEvent) { onDone?(nil) }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 53: onDone?(nil)                                               // esc
        case 36, 76: done(bounds, window: windowUnder(NSPoint(x: bounds.midX, y: bounds.midY)))   // return: whole screen
        default: super.keyDown(with: event)
        }
    }

    private func windowUnder(_ p: NSPoint) -> ScreenWindow? { windows.first { $0.rect.contains(p) }?.info }

    private func done(_ rect: NSRect, window: ScreenWindow?) {
        onDone?(LookSelection(shot: shot, rect: rect, window: window))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.current?.cgContext.draw(shot.image, in: bounds)

        let dim = NSBezierPath(rect: bounds)
        if let t = target {
            dim.append(NSBezierPath(roundedRect: t, xRadius: drag == nil ? 8 : 2, yRadius: drag == nil ? 8 : 2))
            dim.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.42).setFill()
        dim.fill()

        if let t = target {
            let accent = NSColor.controlAccentColor
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = accent.withAlphaComponent(0.9)
            glow.shadowBlurRadius = 10
            glow.set()
            let border = NSBezierPath(roundedRect: t.insetBy(dx: -1, dy: -1), xRadius: drag == nil ? 9 : 3, yRadius: drag == nil ? 9 : 3)
            border.lineWidth = 2
            accent.setStroke()
            border.stroke()
            NSGraphicsContext.restoreGraphicsState()

            if drag != nil {
                NSColor.white.setFill()
                for c in [NSPoint(x: t.minX, y: t.minY), NSPoint(x: t.maxX, y: t.minY), NSPoint(x: t.minX, y: t.maxY), NSPoint(x: t.maxX, y: t.maxY)] {
                    NSBezierPath(ovalIn: NSRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)).fill()
                }
                label("\(Int(t.width)) × \(Int(t.height))", at: NSPoint(x: t.maxX, y: t.minY - 8), anchorRight: true, below: true)
            } else if let hover {
                let info = windows[hover].info
                let name = info.title.isEmpty ? info.app : "\(info.app) · \(info.title)"
                label("\(String(name.prefix(60)))   click to look at this window", at: NSPoint(x: t.minX + 8, y: t.maxY - 8), anchorRight: false, below: true)
            }
        }

        if showsHint {
            let hint = "Drag a box around anything   ·   click a window   ·   ↩ whole screen   ·   esc to cancel"
            label(hint, at: NSPoint(x: bounds.midX, y: bounds.maxY - 54), anchorRight: false, below: true, centered: true, big: true)
        }
    }

    private func label(_ s: String, at p: NSPoint, anchorRight: Bool, below: Bool, centered: Bool = false, big: Bool = false) {
        let font = NSFont.systemFont(ofSize: big ? 13 : 11.5, weight: .semibold)
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = a.size()
        let w = size.width + (big ? 28 : 16), h = size.height + (big ? 12 : 7)
        var x = centered ? p.x - w / 2 : anchorRight ? p.x - w : p.x
        var y = below ? p.y - h : p.y
        x = max(6, min(bounds.maxX - w - 6, x))
        y = max(6, min(bounds.maxY - h - 6, y))
        let r = NSRect(x: x, y: y, width: w, height: h)
        NSColor(calibratedWhite: 0.08, alpha: 0.82).setFill()
        NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let border = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: h / 2, yRadius: h / 2)
        border.lineWidth = 1
        border.stroke()
        a.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2))
    }
}

/// A quick glow around what you picked, fading out, so you see what Proof took.
@MainActor
enum LookFlash {
    static func show(_ rect: NSRect) {
        let w = NSWindow(contentRect: rect.insetBy(dx: -4, dy: -4), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderColor = NSColor.controlAccentColor.cgColor
        v.layer?.borderWidth = 3
        v.layer?.cornerRadius = 6
        v.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        w.contentView = v
        w.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.55
            w.animator().alphaValue = 0
        }, completionHandler: { w.orderOut(nil) })
    }
}
