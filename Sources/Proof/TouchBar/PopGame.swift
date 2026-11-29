import AppKit

/// POP: bubbles appear along the bar and shrink away. Tap them before they're gone. Chain pops
/// for a multiplier; gold bubbles are worth more and slow time down; never tap a bomb. Three lives.
final class PopGame: ArcadeGameView {
    private enum Kind { case normal, gold, bomb }
    private struct Bubble {
        var x, y: Double
        let r: Double
        let hue: Double
        let born: Double
        let life: Double
        let kind: Kind
    }
    private struct Floater { var x, y: Double; let text: String; let color: NSColor; var age: Double }

    private var bubbles: [Bubble] = []
    private var floaters: [Floater] = []
    private var particles = Particles()
    private var lives = 3
    private var combo = 0
    private var gameTime = 0.0
    private var untilNext = 0.4
    private var slowUntil = 0.0
    private var hurt = 0.0

    init() { super.init(key: "pop") }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func resetGame() {
        bubbles = []
        floaters = []
        lives = 3
        combo = 0
        gameTime = 0
        untilNext = 0.5
        slowUntil = 0
    }

    private var multiplier: Int { min(8, 1 + combo / 4) }
    private var spawnGap: Double { max(0.28, 0.8 - gameTime * 0.009) }
    private var lifetime: Double { max(0.75, 1.7 - gameTime * 0.014) }

    override func stepGame(_ dt: Double) {
        particles.step(dt, gravity: -60)
        hurt = max(0, hurt - dt * 2.5)
        for i in floaters.indices { floaters[i].age += dt; floaters[i].y += dt * 18 }
        floaters.removeAll { $0.age > 0.8 }

        guard phase == .running else {
            // Start screen: a few slow bubbles drift by.
            if bubbles.count < 4, Double.random(in: 0...1) < dt * 2 { spawn(life: 3) }
            bubbles.removeAll { clock - $0.born > $0.life }
            return
        }
        let scaled = clock < slowUntil ? dt * 0.5 : dt
        gameTime += scaled
        untilNext -= scaled
        if untilNext <= 0 {
            spawn(life: lifetime)
            untilNext = spawnGap * Double.random(in: 0.7...1.3)
        }
        // Slow time stretches every bubble's life.
        if clock < slowUntil { for i in bubbles.indices { bubbles[i] = stretched(bubbles[i], by: dt - scaled) } }

        var expired: [Bubble] = []
        bubbles.removeAll { b in
            let gone = clock - b.born > b.life
            if gone { expired.append(b) }
            return gone
        }
        for b in expired where b.kind != .bomb {
            lose(at: b.x, b.y, "missed")
        }
    }

    private func stretched(_ b: Bubble, by extra: Double) -> Bubble {
        Bubble(x: b.x, y: b.y, r: b.r, hue: b.hue, born: b.born + extra, life: b.life, kind: b.kind)
    }

    private func spawn(life: Double) {
        let w = Double(bounds.width)
        guard w > 120 else { return }
        var x = 0.0
        for _ in 0..<12 {
            x = Double.random(in: 44...(w - 60))
            if !bubbles.contains(where: { abs($0.x - x) < 34 }) { break }
        }
        let roll = Double.random(in: 0...1)
        let kind: Kind = phase != .running ? .normal : roll < 0.06 ? .gold : (gameTime > 6 && roll < 0.22) ? .bomb : .normal
        bubbles.append(Bubble(x: x, y: 15 + Double.random(in: -2...2), r: kind == .gold ? 9 : Double.random(in: 9...12),
                              hue: Double.random(in: 0...1), born: clock, life: kind == .bomb ? life * 1.4 : life, kind: kind))
    }

    private func lose(at x: Double, _ y: Double, _ why: String) {
        lives -= 1
        combo = 0
        hurt = 1
        floaters.append(Floater(x: x, y: y, text: why, color: .systemRed, age: 0))
        if lives <= 0 { endGame() }
    }

    override func touchDown(at p: NSPoint) {
        let px = Double(p.x), py = Double(p.y)
        guard let i = bubbles.indices.min(by: { abs(bubbles[$0].x - px) < abs(bubbles[$1].x - px) }),
              abs(bubbles[i].x - px) < bubbles[i].r + 10, abs(bubbles[i].y - py) < 20 else {
            combo = 0     // tapping empty space breaks the chain
            return
        }
        let b = bubbles.remove(at: i)
        switch b.kind {
        case .bomb:
            particles.burst(at: b.x, b.y, color: .systemRed, count: 20, speed: 120, size: 2.2)
            lose(at: b.x, b.y, "boom")
        case .gold:
            combo += 1
            let pts = 50 * multiplier
            score += pts
            slowUntil = clock + 2.5
            particles.burst(at: b.x, b.y, color: .systemYellow, count: 18, speed: 110, size: 2)
            floaters.append(Floater(x: b.x, y: b.y, text: "+\(pts) slow-mo", color: .systemYellow, age: 0))
        case .normal:
            combo += 1
            let pts = 10 * multiplier
            score += pts
            particles.burst(at: b.x, b.y, color: Self.hsb(b.hue), count: 12, speed: 90, size: 1.8)
            floaters.append(Floater(x: b.x, y: b.y, text: "+\(pts)", color: Self.hsb(b.hue), age: 0))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        background(NSColor(calibratedRed: 0.02, green: 0.12, blue: 0.16, alpha: 1), NSColor(calibratedRed: 0.0, green: 0.02, blue: 0.05, alpha: 1))
        if clock < slowUntil {
            NSColor.systemYellow.withAlphaComponent(0.07).setFill()
            b.fill()
        }
        if hurt > 0 {
            NSColor.systemRed.withAlphaComponent(CGFloat(0.25 * hurt)).setFill()
            b.fill()
        }

        for bub in bubbles {
            let age = clock - bub.born
            let left = max(0, 1 - age / bub.life)
            let grow = min(1, age / 0.12)
            let r = bub.r * grow * (0.55 + 0.45 * left)
            let rect = NSRect(x: bub.x - r, y: bub.y - r, width: r * 2, height: r * 2)
            let base: NSColor = bub.kind == .gold ? .systemYellow : bub.kind == .bomb ? NSColor(calibratedWhite: 0.12, alpha: 1) : Self.hsb(bub.hue)
            let circle = NSBezierPath(ovalIn: rect)
            NSGradient(colors: [base.blended(withFraction: 0.45, of: .white) ?? base, base, base.shadow(withLevel: 0.35) ?? base])?
                .draw(in: circle, relativeCenterPosition: NSPoint(x: -0.35, y: 0.4))
            // Time left: a ring that drains.
            let ring = NSBezierPath()
            ring.appendArc(withCenter: NSPoint(x: bub.x, y: bub.y), radius: r + 1.8, startAngle: 90, endAngle: 90 - 360 * left, clockwise: true)
            ring.lineWidth = 1.2
            (bub.kind == .bomb ? NSColor.systemRed : NSColor.white).withAlphaComponent(left < 0.3 ? 0.95 : 0.5).setStroke()
            ring.stroke()
            if bub.kind == .bomb {
                text("!", NSPoint(x: bub.x, y: bub.y), Self.font(11, .black), .systemRed, .center)
            } else if bub.kind == .gold {
                text("★", NSPoint(x: bub.x, y: bub.y), Self.font(9, .black), .white, .center)
            } else {
                NSColor.white.withAlphaComponent(0.6).setFill()
                NSBezierPath(ovalIn: NSRect(x: bub.x - r * 0.45, y: bub.y + r * 0.2, width: r * 0.35, height: r * 0.3)).fill()
            }
        }

        particles.draw()
        for f in floaters {
            text(f.text, NSPoint(x: f.x, y: min(26, f.y + 6)), small, f.color.withAlphaComponent(CGFloat(1 - f.age / 0.8)), .center)
        }

        if phase == .running {
            var x: CGFloat = ArcadeGameView.quitInset + 4
            for i in 0..<3 {
                x += text(i < lives ? "♥" : "♡", NSPoint(x: x, y: b.midY), mid, i < lives ? .systemRed : NSColor.white.withAlphaComponent(0.3)) + 2
            }
            text("\(score)", NSPoint(x: b.maxX - 10, y: b.midY + 5), mid, .white, .right)
            if multiplier > 1 {
                text("×\(multiplier)", NSPoint(x: b.maxX - 10, y: b.midY - 6), small, .systemYellow, .right)
            }
        }
        drawIdle(title: "POP", color: .systemPink,
                 hint: "tap bubbles before they vanish  ·  chain for ×8  ·  gold = slow-mo  ·  never tap bombs")
    }
}
