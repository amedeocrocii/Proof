import AppKit

/// CATCH: things fall onto the bar. Slide your finger to move the tray under them. Fruit scores,
/// stars score big, bombs cost a life, and so does dropping fruit. It rains harder as you go.
final class CatchGame: ArcadeGameView {
    private enum Kind { case fruit, star, bomb }
    private struct Drop { var x, y, vy: Double; let kind: Kind; let hue: Double; var spin: Double }
    private struct Floater { var x, y: Double; let text: String; let color: NSColor; var age: Double }

    private let trayWidth = 58.0
    private var trayX = 360.0
    private var targetX = 360.0
    private var drops: [Drop] = []
    private var floaters: [Floater] = []
    private var particles = Particles()
    private var lives = 3
    private var combo = 0
    private var gameTime = 0.0
    private var untilNext = 0.6
    private var hurt = 0.0

    init() { super.init(key: "catch") }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var width: Double { max(300, Double(bounds.width)) }

    override func resetGame() {
        trayX = width / 2
        targetX = trayX
        drops = []
        floaters = []
        lives = 3
        combo = 0
        gameTime = 0
        untilNext = 0.6
    }

    override func touchDown(at p: NSPoint) { targetX = Double(p.x) }
    override func touchMoved(to p: NSPoint) { targetX = Double(p.x) }

    private func spawn() {
        let roll = Double.random(in: 0...1)
        let kind: Kind = roll < 0.07 ? .star : (gameTime > 5 && roll < 0.25) ? .bomb : .fruit
        let minX = Double(Self.quitInset) + 14
        drops.append(Drop(x: Double.random(in: minX...(width - 14)), y: 34,
                          vy: -(28 + min(42, gameTime * 0.9)) * Double.random(in: 0.85...1.15),
                          kind: kind, hue: Double.random(in: 0...1), spin: 0))
    }

    override func stepGame(_ dt: Double) {
        particles.step(dt, gravity: -80)
        hurt = max(0, hurt - dt * 2.5)
        for i in floaters.indices { floaters[i].age += dt; floaters[i].y += dt * 14 }
        floaters.removeAll { $0.age > 0.8 }
        guard phase == .running else { return }

        gameTime += dt
        // The tray follows your finger with a little smoothing.
        trayX += (targetX - trayX) * min(1, dt * 22)
        trayX = max(Double(Self.quitInset) + trayWidth / 2, min(width - trayWidth / 2, trayX))

        untilNext -= dt
        if untilNext <= 0 {
            spawn()
            untilNext = max(0.32, 0.9 - gameTime * 0.012) * Double.random(in: 0.7...1.3)
        }

        let trayTop = 6.0
        var survivors: [Drop] = []
        for var d in drops {
            d.y += d.vy * dt
            d.spin += dt * 4
            if d.y <= trayTop + 4, d.y > trayTop - 3, abs(d.x - trayX) <= trayWidth / 2 + 4 {
                caught(d)
                continue
            }
            if d.y < -6 {
                if d.kind != .bomb { dropped(d) }
                continue
            }
            survivors.append(d)
        }
        drops = survivors
    }

    private func caught(_ d: Drop) {
        switch d.kind {
        case .bomb:
            particles.burst(at: d.x, 8, color: .systemRed, count: 20, speed: 120, size: 2.2)
            lose(at: d.x, "boom")
        case .star:
            combo += 1
            let pts = 50 * (1 + combo / 8)
            score += pts
            particles.burst(at: d.x, 8, color: .systemYellow, count: 16, speed: 100, size: 2)
            floaters.append(Floater(x: d.x, y: 12, text: "+\(pts)", color: .systemYellow, age: 0))
        case .fruit:
            combo += 1
            let pts = 10 * (1 + combo / 8)
            score += pts
            particles.burst(at: d.x, 8, color: Self.hsb(d.hue), count: 8, speed: 70, size: 1.6)
            floaters.append(Floater(x: d.x, y: 12, text: "+\(pts)", color: Self.hsb(d.hue), age: 0))
        }
    }

    private func dropped(_ d: Drop) {
        lose(at: d.x, "dropped")
    }

    private func lose(at x: Double, _ why: String) {
        lives -= 1
        combo = 0
        hurt = 1
        floaters.append(Floater(x: x, y: 12, text: why, color: .systemRed, age: 0))
        if lives <= 0 { endGame() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        background(NSColor(calibratedRed: 0.05, green: 0.10, blue: 0.22, alpha: 1), NSColor(calibratedRed: 0.01, green: 0.02, blue: 0.06, alpha: 1))
        if hurt > 0 {
            NSColor.systemRed.withAlphaComponent(CGFloat(0.25 * hurt)).setFill()
            b.fill()
        }

        for d in drops {
            let r = d.kind == .star ? 5.5 : 4.5
            switch d.kind {
            case .fruit:
                let c = Self.hsb(d.hue, 0.75, 1)
                NSGradient(colors: [c.blended(withFraction: 0.5, of: .white) ?? c, c])?
                    .draw(in: NSBezierPath(ovalIn: NSRect(x: d.x - r, y: d.y - r, width: r * 2, height: r * 2)), relativeCenterPosition: NSPoint(x: -0.4, y: 0.4))
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: d.x, y: d.y + r - 1.5, width: 3, height: 2)).fill()
            case .star:
                let p = NSBezierPath()
                for k in 0..<10 {
                    let a = d.spin + Double(k) * .pi / 5
                    let rr = k % 2 == 0 ? r : r * 0.45
                    let pt = NSPoint(x: d.x + cos(a) * rr, y: d.y + sin(a) * rr)
                    if k == 0 { p.move(to: pt) } else { p.line(to: pt) }
                }
                p.close()
                NSColor.systemYellow.setFill()
                p.fill()
            case .bomb:
                NSColor(calibratedWhite: 0.15, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: d.x - r, y: d.y - r, width: r * 2, height: r * 2)).fill()
                NSColor.systemRed.setStroke()
                let ring = NSBezierPath(ovalIn: NSRect(x: d.x - r, y: d.y - r, width: r * 2, height: r * 2))
                ring.lineWidth = 1
                ring.stroke()
                (Int(clock * 10) % 2 == 0 ? NSColor.systemOrange : NSColor.systemYellow).setFill()
                NSBezierPath(ovalIn: NSRect(x: d.x + 2, y: d.y + r, width: 2.5, height: 2.5)).fill()
            }
        }

        // Tray.
        do {
            let t = NSRect(x: trayX - trayWidth / 2, y: 2, width: trayWidth, height: 5)
            glow(t, .systemTeal, radius: 6)
            NSColor.white.withAlphaComponent(0.5).setFill()
            NSRect(x: t.minX + 3, y: t.maxY - 1.5, width: t.width - 6, height: 0.75).fill()
        }

        particles.draw()
        for f in floaters {
            text(f.text, NSPoint(x: f.x, y: min(26, f.y + 6)), small, f.color.withAlphaComponent(CGFloat(1 - f.age / 0.8)), .center)
        }

        if phase == .running {
            var x: CGFloat = Self.quitInset + 4
            for i in 0..<3 {
                x += text(i < lives ? "♥" : "♡", NSPoint(x: x, y: b.midY + 6), mid, i < lives ? .systemRed : NSColor.white.withAlphaComponent(0.3)) + 2
            }
            text("\(score)", NSPoint(x: b.maxX - 10, y: b.midY + 6), mid, .white, .right)
        }
        drawIdle(title: "CATCH", color: .systemTeal,
                 hint: "slide your finger to move the tray  ·  catch fruit and stars  ·  dodge the bombs  ·  don't drop fruit")
    }
}
