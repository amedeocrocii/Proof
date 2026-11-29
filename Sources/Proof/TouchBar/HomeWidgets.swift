import AppKit

/// Drawn (not stock) Touch Bar widgets: the music page, the mini player and the stats readout.
/// Stock Touch Bar sliders and buttons come with a grey slab behind them; these are drawn
/// straight onto the black bar so they match the rest of Proof.
enum TBDraw {
    private static var cache: [String: NSImage] = [:]

    static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        if let d = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: d, size: size) { return f }
        return base
    }

    /// An SF Symbol tinted one color, cached.
    static func symbol(_ name: String, _ size: CGFloat, _ color: NSColor, weight: NSFont.Weight = .semibold) -> NSImage? {
        let key = "\(name)|\(size)|\(color.description)|\(weight.rawValue)"
        if let hit = cache[key] { return hit }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight)) else { return nil }
        let img = NSImage(size: base.size, flipped: false) { r in
            base.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        cache[key] = img
        return img
    }

    static func draw(_ img: NSImage?, centeredAt p: NSPoint) {
        guard let img else { return }
        img.draw(in: NSRect(x: p.x - img.size.width / 2, y: p.y - img.size.height / 2, width: img.size.width, height: img.size.height))
    }

    /// One line of text, cut with "…" to fit `width`.
    static func line(_ s: String, at p: NSPoint, width: CGFloat, font: NSFont, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
        let h = a.size().height
        a.draw(with: NSRect(x: p.x, y: p.y, width: width, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// A cover image in a small rounded square, with a hairline edge.
    static func cover(_ image: NSImage, in r: NSRect, radius: CGFloat = 4) {
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        clip.addClip()
        image.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        let edge = NSBezierPath(roundedRect: r.insetBy(dx: 0.25, dy: 0.25), xRadius: radius, yRadius: radius)
        edge.lineWidth = 0.5
        edge.stroke()
    }

    static func time(_ s: Double) -> String {
        let t = max(0, Int(s.rounded()))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    static let green = NSColor(calibratedRed: 0.12, green: 0.84, blue: 0.38, alpha: 1)
}

/// Base for drawn widgets: tap regions with a pressed highlight.
class TouchWidget: NSView {
    var pressed: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Which tap region a point is in.
    func region(at p: NSPoint) -> Int? { nil }
    func tapped(_ region: Int) {}
    func dragBegan(at p: NSPoint) -> Bool { false }
    func dragMoved(to p: NSPoint) {}
    func dragEnded(at p: NSPoint) {}
    private var dragging = false

    override func touchesBegan(with event: NSEvent) {
        guard let t = event.touches(matching: .began, in: self).first else { return }
        let p = t.location(in: self)
        if dragBegan(at: p) { dragging = true; return }
        pressed = region(at: p)
        needsDisplay = true
    }

    override func touchesMoved(with event: NSEvent) {
        guard dragging, let t = event.touches(matching: .moved, in: self).first else { return }
        dragMoved(to: t.location(in: self))
    }

    override func touchesEnded(with event: NSEvent) {
        defer { pressed = nil; dragging = false; needsDisplay = true }
        guard let t = event.touches(matching: .ended, in: self).first else { return }
        let p = t.location(in: self)
        if dragging { dragEnded(at: p); return }
        if let r = pressed, region(at: p) == r { tapped(r) }
    }

    override func touchesCancelled(with event: NSEvent) {
        pressed = nil
        dragging = false
        needsDisplay = true
    }
}

/// The music page: song · shuffle ⏮ ⏯ ⏭ repeat · scrubber with times · open player.
final class MusicPanel: TouchWidget {
    var track: NowPlaying.Track? { didSet { needsDisplay = true } }
    /// A player that's running but hasn't let Proof read it yet.
    var blocked: String? { didSet { needsDisplay = true } }
    var artwork: NowPlaying.Artwork? { didSet { needsDisplay = true } }
    var onAllow: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onNext: (() -> Void)?
    var onShuffle: (() -> Void)?
    var onRepeat: (() -> Void)?
    var onOpen: (() -> Void)?
    var onSeek: ((Double) -> Void)?

    private var scrub: Double?
    private var animator: Timer?

    /// Redraws a dozen times a second while it's on the bar and playing: moving equalizer, smooth progress.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animator?.invalidate()
        animator = nil
        guard window != nil else { return }
        let t = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.track?.playing == true || self.scrub != nil else { return }
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(t, forMode: .common)
        animator = t
    }

    private enum R: Int { case song, shuffle, prev, play, next, repeatMode, open }

    // Layout, left to right.
    private var songRect: NSRect { NSRect(x: 4, y: 0, width: 214, height: bounds.height) }
    private func button(_ r: R) -> NSRect {
        let x0: CGFloat = 228
        let widths: [R: (CGFloat, CGFloat)] = [.shuffle: (0, 38), .prev: (38, 44), .play: (82, 46), .next: (128, 44), .repeatMode: (172, 38)]
        let (dx, w) = widths[r] ?? (0, 0)
        return NSRect(x: x0 + dx, y: 0, width: w, height: bounds.height)
    }
    private var seekRect: NSRect { NSRect(x: 452, y: 0, width: bounds.width - 452 - 40, height: bounds.height) }
    private var openRect: NSRect { NSRect(x: bounds.width - 38, y: 0, width: 38, height: bounds.height) }
    private var barRect: NSRect {
        let s = seekRect
        return NSRect(x: s.minX + 38, y: s.midY - 1.5, width: s.width - 80, height: 3)
    }

    override func region(at p: NSPoint) -> Int? {
        if songRect.contains(p) { return R.song.rawValue }
        for r in [R.shuffle, .prev, .play, .next, .repeatMode] where button(r).contains(p) { return r.rawValue }
        if openRect.contains(p) { return R.open.rawValue }
        return nil
    }

    override func tapped(_ region: Int) {
        switch R(rawValue: region) {
        case .song: if track == nil, blocked != nil { onAllow?() } else { onOpen?() }
        case .open: onOpen?()
        case .shuffle: onShuffle?()
        case .prev: onPrevious?()
        case .play: onPlayPause?()
        case .next: onNext?()
        case .repeatMode: onRepeat?()
        case nil: break
        }
    }

    private func fraction(_ p: NSPoint) -> Double {
        Double(max(0, min(1, (p.x - barRect.minX) / barRect.width)))
    }

    override func dragBegan(at p: NSPoint) -> Bool {
        guard seekRect.contains(p), let t = track, t.duration > 0 else { return false }
        scrub = fraction(p)
        needsDisplay = true
        return true
    }

    override func dragMoved(to p: NSPoint) {
        scrub = fraction(p)
        needsDisplay = true
    }

    override func dragEnded(at p: NSPoint) {
        let f = fraction(p)
        scrub = nil
        onSeek?(f)
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let t = track

        // Song: title over artist, with a little equalizer while it plays.
        let s = songRect
        let playing = t?.playing == true
        var tx = s.minX + 26
        if let art = artwork, t != nil {
            // Cover with a soft glow in its own color, and a tiny equalizer in the corner while it plays.
            let r = NSRect(x: s.minX + 4, y: s.midY - 12, width: 24, height: 24)
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = art.tint.withAlphaComponent(0.85)
            glow.shadowBlurRadius = 8
            glow.set()
            art.tint.setFill()
            NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            NSGraphicsContext.restoreGraphicsState()
            TBDraw.cover(art.image, in: r)
            if playing {
                NSColor.black.withAlphaComponent(0.5).setFill()
                NSBezierPath(roundedRect: NSRect(x: r.maxX - 11, y: r.minY + 1, width: 10, height: 9), xRadius: 2, yRadius: 2).fill()
                for i in 0..<3 {
                    let phase = Date().timeIntervalSinceReferenceDate * 6 + Double(i) * 1.7
                    let h = CGFloat(2 + 5 * abs(sin(phase)))
                    NSColor.white.setFill()
                    NSRect(x: r.maxX - 9.5 + CGFloat(i) * 2.6, y: r.minY + 2.5, width: 1.6, height: h).fill()
                }
            }
            tx = r.maxX + 8
        } else {
            let eqX = s.minX + 8
            for i in 0..<3 {
                let phase = Date().timeIntervalSinceReferenceDate * 6 + Double(i) * 1.7
                let h: CGFloat = playing ? CGFloat(5 + 7 * abs(sin(phase))) : 3
                TBDraw.green.withAlphaComponent(playing ? 1 : 0.4).setFill()
                NSBezierPath(roundedRect: NSRect(x: eqX + CGFloat(i) * 4, y: s.midY - h / 2, width: 2.5, height: h), xRadius: 1, yRadius: 1).fill()
            }
            tx = eqX + 18
        }
        let tw = s.maxX - tx - 4
        let idleTitle = blocked.map { "Let Proof see \($0)" } ?? "Nothing playing"
        let idleSub = blocked != nil ? "tap here to allow" : "Open Spotify or Music"
        TBDraw.line(t?.title ?? idleTitle, at: NSPoint(x: tx, y: s.midY - 1), width: tw, font: TBDraw.font(11.5, .semibold),
                    color: t == nil && blocked != nil ? .systemOrange : .white)
        TBDraw.line(t.map { $0.artist.isEmpty ? $0.player : $0.artist } ?? idleSub,
                    at: NSPoint(x: tx, y: s.midY - 12), width: tw, font: TBDraw.font(9, .medium), color: NSColor.white.withAlphaComponent(0.55))

        // Controls.
        func press(_ r: R) {
            guard pressed == r.rawValue else { return }
            NSColor.white.withAlphaComponent(0.14).setFill()
            let rr = button(r).insetBy(dx: 3, dy: 3)
            NSBezierPath(roundedRect: rr, xRadius: rr.height / 2, yRadius: rr.height / 2).fill()
        }
        for r in [R.shuffle, .prev, .play, .next, .repeatMode] { press(r) }
        let shuffleOn = t?.shuffle == true, repeatOn = t?.repeating == true
        let mid = { (r: R) in NSPoint(x: self.button(r).midX, y: b.midY) }
        TBDraw.draw(TBDraw.symbol("shuffle", 12, shuffleOn ? TBDraw.green : NSColor.white.withAlphaComponent(0.55)), centeredAt: mid(.shuffle))
        TBDraw.draw(TBDraw.symbol("backward.fill", 14, .white), centeredAt: mid(.prev))
        let pc = mid(.play)
        TBDraw.green.setFill()
        NSBezierPath(ovalIn: NSRect(x: pc.x - 12, y: pc.y - 12, width: 24, height: 24)).fill()
        TBDraw.draw(TBDraw.symbol(playing ? "pause.fill" : "play.fill", 12, .black, weight: .bold),
                    centeredAt: NSPoint(x: pc.x + (playing ? 0 : 1), y: pc.y))
        TBDraw.draw(TBDraw.symbol("forward.fill", 14, .white), centeredAt: mid(.next))
        TBDraw.draw(TBDraw.symbol("repeat", 12, repeatOn ? TBDraw.green : NSColor.white.withAlphaComponent(0.55)), centeredAt: mid(.repeatMode))
        for (r, on) in [(R.shuffle, shuffleOn), (R.repeatMode, repeatOn)] where on {
            TBDraw.green.setFill()
            let c = mid(r)
            NSBezierPath(ovalIn: NSRect(x: c.x - 1.5, y: 3, width: 3, height: 3)).fill()
        }

        // Scrubber.
        let bar = barRect
        let duration = t?.duration ?? 0
        let pos = scrub.map { $0 * duration } ?? (t?.position(at: Date()) ?? 0)
        let f = duration > 0 ? CGFloat(pos / duration) : 0
        NSColor.white.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        (scrub != nil ? NSColor.white : TBDraw.green).setFill()
        NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: bar.width * f, height: bar.height), xRadius: 1.5, yRadius: 1.5).fill()
        let knob: CGFloat = scrub != nil ? 12 : 8
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 3
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: bar.minX + bar.width * f - knob / 2, y: bar.midY - knob / 2, width: knob, height: knob)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let tf = TBDraw.font(9, .medium)
        let dim = NSColor.white.withAlphaComponent(0.6)
        let elapsed = NSAttributedString(string: TBDraw.time(pos), attributes: [.font: tf, .foregroundColor: scrub != nil ? NSColor.white : dim])
        elapsed.draw(at: NSPoint(x: bar.minX - 6 - elapsed.size().width, y: b.midY - elapsed.size().height / 2))
        let remain = NSAttributedString(string: "-" + TBDraw.time(duration - pos), attributes: [.font: tf, .foregroundColor: dim])
        remain.draw(at: NSPoint(x: bar.maxX + 6, y: b.midY - remain.size().height / 2))

        // Open player.
        if pressed == R.open.rawValue {
            NSColor.white.withAlphaComponent(0.14).setFill()
            let rr = openRect.insetBy(dx: 5, dy: 4)
            NSBezierPath(roundedRect: rr, xRadius: rr.height / 2, yRadius: rr.height / 2).fill()
        }
        TBDraw.draw(TBDraw.symbol("arrow.up.forward.app", 12, NSColor.white.withAlphaComponent(0.7)), centeredAt: NSPoint(x: openRect.midX, y: b.midY))
    }
}

/// Home's song: ⏯ in a green circle, title over artist, a thin progress line. Tap the text for the music page.
final class MiniPlayer: TouchWidget {
    var track: NowPlaying.Track? { didSet { needsDisplay = true } }
    var blocked: String? { didSet { needsDisplay = true } }
    var artwork: NowPlaying.Artwork? { didSet { needsDisplay = true } }
    var onPlayPause: (() -> Void)?
    var onOpen: (() -> Void)?
    var onAllow: (() -> Void)?

    override func region(at p: NSPoint) -> Int? { p.x < 34 ? 0 : 1 }

    override func tapped(_ region: Int) {
        if track == nil, blocked != nil { onAllow?(); return }
        if region == 0 { onPlayPause?() } else { onOpen?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let bg = NSBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
        if let art = artwork, track != nil {
            // A wash of the cover's color, fading to the right.
            NSGradient(starting: art.tint.withAlphaComponent(pressed == 1 ? 0.62 : 0.48), ending: art.tint.withAlphaComponent(0.1))?.draw(in: bg, angle: 0)
        } else {
            NSColor.white.withAlphaComponent(pressed == 1 ? 0.14 : 0.07).setFill()
            bg.fill()
        }
        let playing = track?.playing == true
        let c = NSPoint(x: 17, y: b.midY)
        (pressed == 0 ? TBDraw.green.withAlphaComponent(0.7) : TBDraw.green).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - 11, y: c.y - 11, width: 22, height: 22)).fill()
        TBDraw.draw(TBDraw.symbol(track == nil ? "music.note" : playing ? "pause.fill" : "play.fill", 10, .black, weight: .bold),
                    centeredAt: NSPoint(x: c.x + (playing || track == nil ? 0 : 1), y: c.y))
        var tx: CGFloat = 34
        if let art = artwork, track != nil {
            TBDraw.cover(art.image, in: NSRect(x: 33, y: b.midY - 11, width: 22, height: 22))
            tx = 61
        }
        let tw = b.width - tx - 8
        TBDraw.line(track?.title ?? blocked.map { "Let Proof see \($0)" } ?? "Nothing playing", at: NSPoint(x: tx, y: b.midY - 0.5), width: tw,
                    font: TBDraw.font(10.5, .semibold), color: track == nil && blocked != nil ? .systemOrange : .white)
        TBDraw.line(track.map { $0.artist.isEmpty ? $0.player : $0.artist } ?? (blocked != nil ? "tap to allow" : "tap for music"),
                    at: NSPoint(x: tx, y: b.midY - 11), width: tw, font: TBDraw.font(8.5, .medium), color: NSColor.white.withAlphaComponent(0.55))
        if let t = track, t.duration > 0 {
            let f = CGFloat(t.position(at: Date()) / t.duration)
            NSColor.white.withAlphaComponent(0.15).setFill()
            NSRect(x: tx, y: 3, width: tw, height: 1.5).fill()
            TBDraw.green.setFill()
            NSRect(x: tx, y: 3, width: tw * f, height: 1.5).fill()
        }
    }
}

/// Home's stats: CPU, memory and battery, each with a small level bar. Tap for Activity Monitor.
final class StatsView: TouchWidget {
    var sample: LiveStats.Sample? { didSet { needsDisplay = true } }
    var onTap: (() -> Void)?

    override func region(at p: NSPoint) -> Int? { 0 }
    override func tapped(_ region: Int) { onTap?() }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSColor.white.withAlphaComponent(pressed != nil ? 0.14 : 0.07).setFill()
        NSBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7).fill()
        guard let s = sample else { return }
        var items: [(String, Int, Int)] = [("cpu", s.cpu, 0), ("memorychip", s.memory, 1)]
        if let bat = s.battery { items.append((s.charging ? "bolt.fill" : "battery.75", bat, 2)) }
        let w = (b.width - 8) / CGFloat(items.count)
        for (i, it) in items.enumerated() {
            let x = 4 + CGFloat(i) * w
            let v = it.1
            // CPU: high is bad. Battery: low is bad. Memory: macOS's own pressure, because a full-looking
            // RAM bar is normal on a Mac (it keeps files cached) and only pressure means it's short.
            let color: NSColor
            switch it.2 {
            case 1: color = s.pressure >= 4 ? .systemRed : s.pressure >= 2 ? .systemYellow : TBDraw.green
            case 2: color = v < 20 ? .systemRed : v < 45 ? .systemYellow : TBDraw.green
            default: color = v > 80 ? .systemRed : v > 55 ? .systemYellow : TBDraw.green
            }
            TBDraw.draw(TBDraw.symbol(it.0, 8.5, NSColor.white.withAlphaComponent(0.6)), centeredAt: NSPoint(x: x + 8, y: b.midY + 4))
            let a = NSAttributedString(string: "\(v)%", attributes: [.font: TBDraw.font(10, .semibold), .foregroundColor: NSColor.white])
            a.draw(at: NSPoint(x: x + 15, y: b.midY + 4 - a.size().height / 2))
            let bar = NSRect(x: x + 4, y: 6, width: w - 8, height: 2.5)
            NSColor.white.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.2, yRadius: 1.2).fill()
            color.setFill()
            NSBezierPath(roundedRect: NSRect(x: bar.minX, y: bar.minY, width: bar.width * CGFloat(v) / 100, height: bar.height), xRadius: 1.2, yRadius: 1.2).fill()
        }
    }
}

/// A focus round running in Desk, read from Desk's saved timer state (Desk writes it on start,
/// pause and stop). Proof only reads it.
struct DeskFocus: Equatable {
    enum Phase: String { case work, shortBreak, longBreak }
    let phase: Phase
    let endsAt: Date?
    let paused: TimeInterval?
    let total: TimeInterval
    let round: Int
    let rounds: Int
    let label: String

    func remaining(_ now: Date = Date()) -> TimeInterval {
        if let paused { return paused }
        return max(0, (endsAt ?? now).timeIntervalSince(now))
    }

    func progress(_ now: Date = Date()) -> Double { total > 0 ? 1 - remaining(now) / total : 0 }

    static func current() -> DeskFocus? {
        let app = "app.desk.local" as CFString
        CFPreferencesAppSynchronize(app)
        guard let state = CFPreferencesCopyAppValue("focusState" as CFString, app) as? [String: Any],
              let raw = state["phase"] as? String, let phase = Phase(rawValue: raw) else { return nil }
        let paused = state["paused"] as? Double ?? -1
        let end = Date(timeIntervalSince1970: state["endsAt"] as? Double ?? 0)
        guard paused >= 0 || end > Date() else { return nil }
        let preset = state["preset"] as? [Int] ?? []
        return DeskFocus(phase: phase, endsAt: paused >= 0 ? nil : end, paused: paused >= 0 ? paused : nil,
                         total: state["total"] as? Double ?? 1500, round: state["round"] as? Int ?? 1,
                         rounds: preset.count == 4 ? preset[3] : 4, label: state["label"] as? String ?? "")
    }
}

/// Home's left edge while a Desk focus round runs: an hourglass with sand falling, the time left,
/// and which round. Purple while you focus, green on a break, dimmed when paused.
final class FocusBadge: TouchWidget {
    var focus: DeskFocus? { didSet { needsDisplay = true } }
    private var animator: Timer?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animator?.invalidate()
        animator = nil
        guard window != nil else { return }
        let t = Timer(timeInterval: 1.0 / 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
        RunLoop.main.add(t, forMode: .common)
        animator = t
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let f = focus else { return }
        let b = bounds
        let now = Date()
        let paused = f.paused != nil
        let color: NSColor = f.phase == .work ? .systemPurple : TBDraw.green
        let bg = NSBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
        NSGradient(starting: color.withAlphaComponent(paused ? 0.18 : 0.42), ending: color.withAlphaComponent(0.08))?.draw(in: bg, angle: 0)

        // Hourglass: sand on top is time left, sand below is time done, a thin stream while it runs.
        let left = CGFloat(1 - f.progress(now))
        let gx: CGFloat = 13, top = b.midY + 10, bottom = b.midY - 10, half: CGFloat = 6.5
        let glass = NSBezierPath()
        glass.move(to: NSPoint(x: gx - half, y: top))
        glass.line(to: NSPoint(x: gx + half, y: top))
        glass.line(to: NSPoint(x: gx + 1, y: b.midY))
        glass.line(to: NSPoint(x: gx + half, y: bottom))
        glass.line(to: NSPoint(x: gx - half, y: bottom))
        glass.line(to: NSPoint(x: gx - 1, y: b.midY))
        glass.close()
        NSColor.white.withAlphaComponent(0.1).setFill()
        glass.fill()

        let sand = color.withAlphaComponent(paused ? 0.5 : 1)
        NSGraphicsContext.saveGraphicsState()
        glass.addClip()
        sand.setFill()
        // Top chamber: a triangle that shrinks toward the neck.
        let topH = (top - b.midY) * left
        if topH > 0.3 {
            let w = half * left
            let p = NSBezierPath()
            p.move(to: NSPoint(x: gx - w, y: b.midY + topH))
            p.line(to: NSPoint(x: gx + w, y: b.midY + topH))
            p.line(to: NSPoint(x: gx, y: b.midY))
            p.close()
            p.fill()
        }
        // Bottom chamber: a growing mound.
        let botH = (b.midY - bottom) * (1 - left)
        if botH > 0.3 {
            NSRect(x: gx - half, y: bottom, width: half * 2, height: botH).fill()
        }
        // The stream, flickering.
        if !paused, left > 0.01 {
            let flick = 0.6 + 0.4 * CGFloat(abs(sin(now.timeIntervalSinceReferenceDate * 9)))
            sand.withAlphaComponent(flick).setFill()
            NSRect(x: gx - 0.5, y: bottom + botH, width: 1, height: b.midY - bottom - botH).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.55).setStroke()
        glass.lineWidth = 0.8
        glass.stroke()
        NSColor.white.withAlphaComponent(0.7).setFill()
        NSRect(x: gx - half - 1.5, y: top, width: half * 2 + 3, height: 1.2).fill()
        NSRect(x: gx - half - 1.5, y: bottom - 1.2, width: half * 2 + 3, height: 1.2).fill()

        // Time left and the round.
        let secs = Int(f.remaining(now).rounded(.up))
        let time = NSAttributedString(string: String(format: "%d:%02d", secs / 60, secs % 60),
                                      attributes: [.font: TBDraw.font(12, .bold), .foregroundColor: NSColor.white.withAlphaComponent(paused ? 0.6 : 1)])
        time.draw(at: NSPoint(x: 26, y: b.midY - 1))
        let sub = paused ? "PAUSED" : f.phase == .work ? "FOCUS \(f.round)/\(f.rounds)" : "BREAK"
        TBDraw.line(sub, at: NSPoint(x: 26, y: b.midY - 11), width: b.width - 28, font: TBDraw.font(7.5, .heavy),
                    color: color.blended(withFraction: 0.35, of: .white) ?? color)
    }
}
