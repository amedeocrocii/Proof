import AppKit

/// A game that lives in the Touch Bar arcade.
protocol ArcadeGame: NSView {
    /// On its start or game-over screen (the arcade shows "‹ Games" then).
    var isIdle: Bool { get }
    var idleChanged: (() -> Void)? { get set }
    func pause()
    func appear()
    /// The ✕ on the left during a round: end it now and show the result.
    func quit()
}

extension ScalpGameView: ArcadeGame {}

/// Shared plumbing for the arcade games: a 30 fps loop that only runs while the page is on
/// screen, start / game-over screens, best score, touch routing and drawing helpers.
class ArcadeGameView: NSView, ArcadeGame {
    enum Phase { case ready, running, over }

    private(set) var phase: Phase = .ready
    var idleChanged: (() -> Void)?
    var isIdle: Bool { phase != .running }

    /// Seconds the view has been animating; drives pulses and wobbles.
    private(set) var clock = 0.0
    var score = 0
    private(set) var newBest = false
    private var overAt = Date.distantPast
    private var timer: Timer?
    private var last = Date()
    let key: String

    var best: Int {
        get { UserDefaults.standard.integer(forKey: "arcade.\(key).best") }
        set { UserDefaults.standard.set(newValue, forKey: "arcade.\(key).best") }
    }

    /// The left edge the arcade's "‹ Games" chip covers on idle screens.
    static let chipInset: CGFloat = 64
    /// During a round only a small ✕ sits there; games keep this much clear.
    static let quitInset: CGFloat = 26

    /// How "best" reads (React shows milliseconds).
    var bestText: String { "\(best)" }

    init(key: String) {
        self.key = key
        super.init(frame: .zero)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 2
    }

    func pause() {
        timer?.invalidate()
        timer = nil
    }

    func appear() {
        guard timer == nil else { return }
        last = Date()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.frameTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func frameTick() {
        let now = Date()
        let dt = min(0.05, now.timeIntervalSince(last))
        last = now
        clock += dt
        stepGame(dt)
        needsDisplay = true
    }

    // MARK: For subclasses

    /// Put everything back for a new round.
    func resetGame() {}
    /// Advance the world by `dt` seconds (also called on idle screens, for background motion).
    func stepGame(_ dt: Double) {}
    func touchDown(at p: NSPoint) {}
    func touchMoved(to p: NSPoint) {}
    func touchUp(at p: NSPoint) {}
    /// Replaces "123 score" on the game-over screen (e.g. "avg 231 ms").
    var resultText: String? { nil }
    /// Called when the ✕ ends a round early. Default: just end it.
    func willQuit() {}

    func quit() {
        guard phase == .running else { return }
        willQuit()
        endGame()
    }

    final func begin() {
        score = 0
        newBest = false
        resetGame()
        phase = .running
        idleChanged?()
    }

    final func endGame() {
        guard phase == .running else { return }
        phase = .over
        overAt = Date()
        if score > best {
            newBest = best > 0
            best = score
        }
        idleChanged?()
    }

    override func touchesBegan(with event: NSEvent) {
        for t in event.touches(matching: .began, in: self) {
            let p = t.location(in: self)
            switch phase {
            case .running: touchDown(at: p)
            case .ready: begin()
            case .over:
                // Back to the how-to-play screen first, every time; the next tap starts.
                if Date().timeIntervalSince(overAt) > 0.7 {
                    phase = .ready
                    idleChanged?()
                }
            }
        }
    }

    override func touchesMoved(with event: NSEvent) {
        guard phase == .running else { return }
        for t in event.touches(matching: .moved, in: self) { touchMoved(to: t.location(in: self)) }
    }

    override func touchesEnded(with event: NSEvent) {
        guard phase == .running else { return }
        for t in event.touches(matching: .ended, in: self) { touchUp(at: t.location(in: self)) }
    }

    // MARK: Drawing helpers

    enum Anchor { case left, center, right }

    static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        if let d = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: d, size: size) { return f }
        return base
    }

    let small = ArcadeGameView.font(9, .semibold)
    let mid = ArcadeGameView.font(11, .semibold)
    let big = ArcadeGameView.font(13, .heavy)

    func background(_ top: NSColor, _ bottom: NSColor) {
        NSGradient(starting: top, ending: bottom)?.draw(in: bounds, angle: -90)
    }

    @discardableResult
    func text(_ s: String, _ p: NSPoint, _ font: NSFont, _ color: NSColor, _ anchor: Anchor = .left, kern: CGFloat = 0) -> CGFloat {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .kern: kern])
        let size = a.size()
        let x: CGFloat = anchor == .left ? p.x : anchor == .center ? p.x - size.width / 2 : p.x - size.width
        a.draw(at: NSPoint(x: x, y: p.y - size.height / 2))
        return size.width
    }

    @discardableResult
    func pill(_ s: String, _ p: NSPoint, _ font: NSFont, text color: NSColor, fill: NSColor, _ anchor: Anchor = .left) -> CGFloat {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
        let size = a.size()
        let w = size.width + 14, h = min(bounds.height - 4, size.height + 4)
        let x: CGFloat = anchor == .left ? p.x : anchor == .center ? p.x - w / 2 : p.x - w
        let r = NSRect(x: x, y: p.y - h / 2, width: w, height: h)
        fill.setFill()
        NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2).fill()
        a.draw(at: NSPoint(x: r.minX + 7, y: r.midY - size.height / 2))
        return w
    }

    func glow(_ rect: NSRect, _ color: NSColor, radius: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = color
        shadow.shadowBlurRadius = radius
        shadow.shadowOffset = .zero
        shadow.set()
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: min(2, rect.height / 2), yRadius: min(2, rect.height / 2)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Start and game-over screens, drawn over the (dimmed) game.
    func drawIdle(title: String, color: NSColor, hint: String, scoreLabel: String = "score") {
        guard phase != .running else { return }
        NSColor.black.withAlphaComponent(phase == .ready ? 0.45 : 0.6).setFill()
        bounds.fill()
        let y = bounds.midY
        var x = Self.chipInset + 6
        x += text(title, NSPoint(x: x, y: y), Self.font(14, .heavy), color, kern: 2) + 14
        if phase == .ready {
            x += text(hint, NSPoint(x: x, y: y), small, NSColor.white.withAlphaComponent(0.8)) + 14
            if best > 0 { text("best \(bestText)", NSPoint(x: bounds.maxX - 10, y: y), small, NSColor.white.withAlphaComponent(0.45), .right) }
        } else {
            x += pill(resultText ?? "\(score) \(scoreLabel)", NSPoint(x: x, y: y), mid, text: .white, fill: color.withAlphaComponent(0.35)) + 10
            if newBest {
                pill("NEW BEST", NSPoint(x: x, y: y), small, text: .black, fill: .systemYellow)
            } else {
                text("best \(bestText)", NSPoint(x: x, y: y), small, NSColor.white.withAlphaComponent(0.55))
            }
            text("tap to continue", NSPoint(x: bounds.maxX - 10, y: y), small, NSColor.white.withAlphaComponent(0.8), .right)
        }
    }

    static func hsb(_ h: Double, _ s: Double = 0.7, _ b: Double = 0.98, _ a: Double = 1) -> NSColor {
        NSColor(calibratedHue: CGFloat(h.truncatingRemainder(dividingBy: 1)), saturation: CGFloat(s), brightness: CGFloat(b), alpha: CGFloat(a))
    }
}

/// Little bursts for pops, crashes and coins.
struct Particles {
    struct P { var x, y, vx, vy, life, maxLife: Double; var color: NSColor; var size: Double }
    private(set) var items: [P] = []

    mutating func burst(at x: Double, _ y: Double, color: NSColor, count: Int = 12, speed: Double = 90, size: Double = 2) {
        for _ in 0..<count {
            let a = Double.random(in: 0..<(2 * .pi)), v = Double.random(in: 0.3...1) * speed
            let life = Double.random(in: 0.35...0.7)
            items.append(P(x: x, y: y, vx: cos(a) * v, vy: sin(a) * v, life: life, maxLife: life, color: color, size: size))
        }
    }

    mutating func step(_ dt: Double, gravity: Double = -160) {
        for i in items.indices {
            items[i].x += items[i].vx * dt
            items[i].y += items[i].vy * dt
            items[i].vy += gravity * dt
            items[i].vx *= 0.97
            items[i].life -= dt
        }
        items.removeAll { $0.life <= 0 }
    }

    func draw() {
        for p in items {
            p.color.withAlphaComponent(CGFloat(max(0, p.life / p.maxLife))).setFill()
            NSBezierPath(ovalIn: NSRect(x: p.x - p.size / 2, y: p.y - p.size / 2, width: p.size, height: p.size)).fill()
        }
    }
}

/// The Games page: a row of game cards, then the game you picked. "‹ Games" (left edge, on start
/// and game-over screens) goes back to the cards. A game you leave mid-round is paused, not lost.
final class ArcadeView: NSView {
    struct Entry {
        let id: String
        let name: String
        let tagline: String
        let symbol: String
        let color: NSColor
        let make: () -> ArcadeGame
        let best: () -> String
    }

    private let entries: [Entry] = [
        Entry(id: "scalp", name: "Scalp", tagline: "futures", symbol: "chart.bar.xaxis", color: .systemYellow,
              make: { ScalpGameView(frame: .zero) },
              best: {
                  guard let b = UserDefaults.standard.object(forKey: "scalp.best") as? Double else { return "" }
                  return "\(b >= 0 ? "+" : "−")$\(Int(abs(b).rounded()))"
              }),
        Entry(id: "dash", name: "Dash", tagline: "runner", symbol: "figure.run", color: .systemCyan,
              make: { DashGame() }, best: { ArcadeView.bestText("dash") }),
        Entry(id: "pop", name: "Pop", tagline: "bubbles", symbol: "circle.hexagongrid.fill", color: .systemPink,
              make: { PopGame() }, best: { ArcadeView.bestText("pop") }),
        Entry(id: "stack", name: "Stack", tagline: "tower", symbol: "square.stack.3d.up.fill", color: .systemOrange,
              make: { StackGame() }, best: { ArcadeView.bestText("stack") }),
        Entry(id: "beat", name: "Beat", tagline: "rhythm", symbol: "music.quarternote.3", color: .magenta,
              make: { BeatGame() }, best: { ArcadeView.bestText("beat") }),
        Entry(id: "catch", name: "Catch", tagline: "slide", symbol: "tray.fill", color: .systemTeal,
              make: { CatchGame() }, best: { ArcadeView.bestText("catch") }),
        Entry(id: "react", name: "React", tagline: "reflex", symbol: "bolt.fill", color: .systemGreen,
              make: { ReactGame() },
              best: {
                  let b = UserDefaults.standard.integer(forKey: "arcade.react.best")
                  return b > 0 ? "\(1000 - b) ms" : ""
              }),
        Entry(id: "echo", name: "Echo", tagline: "memory", symbol: "waveform", color: .systemPurple,
              make: { EchoGame() }, best: { ArcadeView.bestText("echo") }),
    ]

    private static func bestText(_ key: String) -> String {
        let b = UserDefaults.standard.integer(forKey: "arcade.\(key).best")
        return b > 0 ? "\(b)" : ""
    }

    private var games: [String: ArcadeGame] = [:]
    private var current: ArcadeGame?
    private var visible = false
    private let chip = BackChip(frame: .zero)
    private var iconCache: [String: NSImage] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        chip.onTap = { [weak self] in
            guard let self, let game = self.current else { return }
            if game.isIdle { self.showMenu() } else { game.quit() }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The page is on screen / gone.
    func appear() {
        visible = true
        current?.appear()
    }

    func pause() {
        visible = false
        current?.pause()
    }

    private func open(_ e: Entry) {
        let game = games[e.id] ?? e.make()
        games[e.id] = game
        current = game
        game.translatesAutoresizingMaskIntoConstraints = false
        addSubview(game)
        NSLayoutConstraint.activate([
            game.leadingAnchor.constraint(equalTo: leadingAnchor),
            game.trailingAnchor.constraint(equalTo: trailingAnchor),
            game.topAnchor.constraint(equalTo: topAnchor),
            game.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        chip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chip)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: leadingAnchor),
            chip.topAnchor.constraint(equalTo: topAnchor),
            chip.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        if chip.widthConstraint == nil {
            chip.widthConstraint = chip.widthAnchor.constraint(equalToConstant: ArcadeGameView.chipInset)
            chip.widthConstraint?.isActive = true
        }
        game.idleChanged = { [weak self, weak game] in
            guard let self, let game, self.current === game else { return }
            self.chip.mode = game.isIdle ? .back : .quit
        }
        chip.mode = game.isIdle ? .back : .quit
        if visible { game.appear() }
    }

    private func showMenu() {
        current?.pause()
        current?.removeFromSuperview()
        chip.removeFromSuperview()
        current = nil
        needsDisplay = true
    }

    // MARK: Menu

    override func touchesBegan(with event: NSEvent) {
        guard current == nil, let t = event.touches(matching: .began, in: self).first else { return }
        let x = t.location(in: self).x
        let i = Int(x / (bounds.width / CGFloat(entries.count)))
        if entries.indices.contains(i) { open(entries[i]) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard current == nil else { return }
        let b = bounds
        NSColor(calibratedWhite: 0.04, alpha: 1).setFill()
        b.fill()
        let gap: CGFloat = 4
        let w = (b.width - gap * CGFloat(entries.count + 1)) / CGFloat(entries.count)
        for (i, e) in entries.enumerated() {
            let r = NSRect(x: gap + CGFloat(i) * (w + gap), y: 2, width: w, height: b.height - 4)
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            NSGradient(starting: e.color.withAlphaComponent(0.55), ending: e.color.withAlphaComponent(0.18))?.draw(in: path, angle: 0)
            e.color.withAlphaComponent(0.6).setStroke()
            path.lineWidth = 0.75
            path.stroke()

            let img = icon(e.symbol)
            img.draw(in: NSRect(x: r.minX + 8, y: r.midY - img.size.height / 2, width: img.size.width, height: img.size.height))
            let tx = r.minX + 14 + img.size.width
            let name = NSAttributedString(string: e.name, attributes: [.font: ArcadeGameView.font(11, .heavy), .foregroundColor: NSColor.white])
            let sub = e.best()
            let detail = NSAttributedString(string: sub.isEmpty ? e.tagline : "★ \(sub)",
                                            attributes: [.font: ArcadeGameView.font(8, .semibold),
                                                         .foregroundColor: NSColor.white.withAlphaComponent(0.7)])
            name.draw(at: NSPoint(x: tx, y: r.midY - 1))
            detail.draw(at: NSPoint(x: tx, y: r.midY - detail.size().height))
        }
    }

    private func icon(_ symbol: String) -> NSImage {
        if let hit = iconCache[symbol] { return hit }
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .bold)
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return NSImage()
        }
        let tinted = NSImage(size: base.size, flipped: false) { r in
            base.draw(in: r)
            NSColor.white.set()
            r.fill(using: .sourceAtop)
            return true
        }
        iconCache[symbol] = tinted
        return tinted
    }
}

/// Left edge of a game: "‹ Games" on its start and game-over screens, a small ✕ during a round.
private final class BackChip: NSView {
    enum Mode { case back, quit }
    var onTap: (() -> Void)?
    var widthConstraint: NSLayoutConstraint?
    var mode: Mode = .back {
        didSet {
            widthConstraint?.constant = mode == .back ? ArcadeGameView.chipInset : ArcadeGameView.quitInset
            needsDisplay = true
        }
    }
    private var pressed = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func touchesBegan(with event: NSEvent) { pressed = true; needsDisplay = true }
    override func touchesEnded(with event: NSEvent) {
        pressed = false
        needsDisplay = true
        onTap?()
    }
    override func touchesCancelled(with event: NSEvent) { pressed = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        switch mode {
        case .back:
            let r = NSRect(x: 4, y: 4, width: bounds.width - 8, height: bounds.height - 8)
            NSColor.white.withAlphaComponent(pressed ? 0.3 : 0.16).setFill()
            NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
            let a = NSAttributedString(string: "‹ Games", attributes: [.font: ArcadeGameView.font(10, .bold), .foregroundColor: NSColor.white])
            let s = a.size()
            a.draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2))
        case .quit:
            let d: CGFloat = 18
            let r = NSRect(x: (bounds.width - d) / 2, y: (bounds.height - d) / 2, width: d, height: d)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(ovalIn: r).fill()
            NSColor.white.withAlphaComponent(pressed ? 0.45 : 0.22).setFill()
            NSBezierPath(ovalIn: r).fill()
            TBDraw.draw(TBDraw.symbol("xmark", 8, .white, weight: .bold), centeredAt: NSPoint(x: r.midX, y: r.midY))
        }
    }
}
