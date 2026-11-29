import AppKit

/// DASH: an endless neon runner. Tap to jump, tap again in the air to double jump, stay on the
/// ground under the purple bars. Grab coins. It speeds up as you go.
final class DashGame: ArcadeGameView {
    private enum Kind { case spike, block, hang, coin }
    private struct Thing { var x, y, w, h: Double; let kind: Kind; var taken = false }

    private let ground = 3.0
    private let playerX = 84.0
    private let size = 8.0
    private let gravity = 1150.0
    private let jumpSpeed = 205.0

    private var y = 3.0
    private var vy = 0.0
    private var jumpsLeft = 2
    private var spin = 0.0
    private var speed = 220.0
    private var distance = 0.0
    private var coins = 0
    private var things: [Thing] = []
    private var untilNext = 200.0
    private var lastKind: Kind = .coin
    private var particles = Particles()
    private var stars: [(x: Double, y: Double, depth: Double)] = []
    private var trail: [(x: Double, y: Double)] = []
    private var dead = false
    private var shake = 0.0

    init() {
        super.init(key: "dash")
        for _ in 0..<40 { stars.append((Double.random(in: 0...760), Double.random(in: 6...29), Double.random(in: 0.15...0.6))) }
        resetGame()
        dead = true   // the start screen shows an empty, scrolling track
        things = []
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func resetGame() {
        y = ground
        vy = 0
        jumpsLeft = 2
        spin = 0
        speed = 220
        distance = 0
        coins = 0
        things = []
        untilNext = 260
        lastKind = .coin
        trail = []
        dead = false
    }

    override func touchDown(at p: NSPoint) {
        guard !dead, jumpsLeft > 0 else { return }
        vy = jumpsLeft == 2 ? jumpSpeed : jumpSpeed * 0.85
        jumpsLeft -= 1
        particles.burst(at: playerX + size / 2, y, color: .systemCyan, count: 5, speed: 40, size: 1.5)
    }

    override func stepGame(_ dt: Double) {
        particles.step(dt)
        shake = max(0, shake - dt * 3)
        let scroll = (phase == .running && !dead ? speed : 60) * dt
        for i in stars.indices {
            stars[i].x -= scroll * stars[i].depth
            if stars[i].x < -2 { stars[i].x += Double(bounds.width) + 4; stars[i].y = Double.random(in: 6...29) }
        }
        guard phase == .running, !dead else { return }

        speed = min(500, 220 + distance * 0.018)
        distance += scroll
        score = Int(distance / 10) + coins * 5

        // Player.
        vy -= gravity * dt
        y += vy * dt
        if y <= ground {
            y = ground
            vy = 0
            jumpsLeft = 2
            spin = (spin / 90).rounded() * 90
        } else {
            spin -= 540 * dt
        }
        trail.append((playerX, y))
        if trail.count > 8 { trail.removeFirst() }

        // World.
        for i in things.indices { things[i].x -= scroll }
        things.removeAll { $0.x + $0.w < -10 }
        untilNext -= scroll
        if untilNext <= 0 { spawn() }

        // Collisions.
        let me = NSRect(x: playerX + 1, y: y + 1, width: size - 2, height: size - 2)
        for i in things.indices {
            let t = things[i]
            var r = NSRect(x: t.x, y: t.y, width: t.w, height: t.h)
            if t.kind == .spike { r = r.insetBy(dx: 2, dy: 0); r.size.height -= 2 }
            guard me.intersects(r) else { continue }
            if t.kind == .coin {
                if !t.taken {
                    things[i].taken = true
                    coins += 1
                    particles.burst(at: t.x + t.w / 2, t.y + t.h / 2, color: .systemYellow, count: 8, speed: 60, size: 1.5)
                }
            } else {
                crash()
                return
            }
        }
    }

    private func spawn() {
        let w = Double(bounds.width) + 20
        let ease = speed / 220
        var kinds: [Kind] = [.spike, .block, .coin]
        if distance > 600, lastKind != .hang { kinds.append(.hang) }
        if distance > 1500 { kinds += [.spike, .hang] }
        let kind = kinds.randomElement()!
        switch kind {
        case .spike:
            let n = distance > 2500 && Bool.random() ? 2 : 1
            for k in 0..<n { things.append(Thing(x: w + Double(k) * 10, y: ground, w: 9, h: 8, kind: .spike)) }
        case .block:
            let bw = Double.random(in: 12...(distance > 2000 ? 34 : 22))
            things.append(Thing(x: w, y: ground, w: bw, h: Double.random(in: 8...12), kind: .block))
            if Bool.random() { things.append(Thing(x: w + bw / 2 - 3, y: 22, w: 6, h: 6, kind: .coin)) }
        case .hang:
            let hw = Double.random(in: 28...60)
            things.append(Thing(x: w, y: 13.5, w: hw, h: 20, kind: .hang))
            things.append(Thing(x: w + hw / 2 - 3, y: 5, w: 6, h: 6, kind: .coin))
        case .coin:
            let high = Bool.random()
            for k in 0..<3 { things.append(Thing(x: w + Double(k) * 14, y: high ? 19 : 5, w: 6, h: 6, kind: .coin)) }
        }
        lastKind = kind
        // Gaps scale with speed so there's always time to land and react.
        untilNext = Double.random(in: 150...280) * ease * (kind == .hang ? 1.3 : 1)
    }

    private func crash() {
        dead = true
        shake = 1
        particles.burst(at: playerX + size / 2, y + size / 2, color: .systemCyan, count: 22, speed: 140, size: 2.2)
        particles.burst(at: playerX + size / 2, y + size / 2, color: .systemPink, count: 12, speed: 100, size: 1.8)
        endGame()
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        background(NSColor(calibratedRed: 0.10, green: 0.04, blue: 0.20, alpha: 1), NSColor(calibratedRed: 0.01, green: 0.01, blue: 0.05, alpha: 1))

        NSGraphicsContext.saveGraphicsState()
        if shake > 0 {
            let t = NSAffineTransform()
            t.translateX(by: CGFloat(Double.random(in: -2...2) * shake), yBy: CGFloat(Double.random(in: -1...1) * shake))
            t.concat()
        }

        for s in stars {
            NSColor.white.withAlphaComponent(CGFloat(s.depth * 0.9)).setFill()
            let d = CGFloat(s.depth * 2.2)
            NSRect(x: s.x, y: s.y, width: d, height: d).fill()
        }

        // Ground: neon line with a glow and scrolling ticks.
        glow(NSRect(x: 0, y: ground - 1.5, width: Double(b.width), height: 1.2), .systemCyan, radius: 4)
        NSColor.systemCyan.withAlphaComponent(0.35).setFill()
        let offset = distance.truncatingRemainder(dividingBy: 24)
        var gx = -offset
        while gx < Double(b.width) {
            NSRect(x: gx, y: 0, width: 1, height: ground - 1.5).fill()
            gx += 24
        }

        for t in things {
            switch t.kind {
            case .spike:
                let p = NSBezierPath()
                p.move(to: NSPoint(x: t.x, y: t.y))
                p.line(to: NSPoint(x: t.x + t.w / 2, y: t.y + t.h))
                p.line(to: NSPoint(x: t.x + t.w, y: t.y))
                p.close()
                NSColor.systemOrange.setFill()
                p.fill()
            case .block:
                glow(NSRect(x: t.x, y: t.y, width: t.w, height: t.h), .systemPink, radius: 5)
                NSColor.white.withAlphaComponent(0.35).setFill()
                NSRect(x: t.x + 2, y: t.y + t.h - 2.5, width: t.w - 4, height: 1).fill()
            case .hang:
                glow(NSRect(x: t.x, y: t.y, width: t.w, height: t.h), .systemPurple, radius: 5)
                NSColor.white.withAlphaComponent(0.3).setFill()
                NSRect(x: t.x + 2, y: t.y + 1.5, width: t.w - 4, height: 1).fill()
            case .coin:
                guard !t.taken else { continue }
                let wob = 1 - 0.35 * abs(sin(clock * 6 + t.x / 20))
                let cw = t.w * wob
                NSColor.systemYellow.setFill()
                NSBezierPath(ovalIn: NSRect(x: t.x + (t.w - cw) / 2, y: t.y, width: cw, height: t.h)).fill()
                NSColor.white.withAlphaComponent(0.7).setFill()
                NSBezierPath(ovalIn: NSRect(x: t.x + t.w / 2 - 1, y: t.y + t.h - 3, width: 2, height: 2)).fill()
            }
        }

        // Player: a spinning neon cube with a trail.
        if !(dead && phase == .over) || phase == .ready {
            if phase == .running {
                for (i, p) in trail.enumerated() {
                    let a = CGFloat(i) / CGFloat(max(1, trail.count)) * 0.35
                    NSColor.systemCyan.withAlphaComponent(a).setFill()
                    let back = Double(trail.count - i) * 3
                    NSRect(x: p.x - back, y: p.y + 2, width: size - 4, height: size - 4).fill()
                }
            }
            NSGraphicsContext.saveGraphicsState()
            let t = NSAffineTransform()
            t.translateX(by: playerX + size / 2, yBy: y + size / 2)
            t.rotate(byDegrees: CGFloat(spin))
            t.concat()
            glow(NSRect(x: -size / 2, y: -size / 2, width: size, height: size), .systemCyan, radius: 6)
            NSColor.white.setFill()
            NSRect(x: -size / 2 + 2, y: -size / 2 + 2, width: size - 4, height: size - 4).fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        particles.draw()
        NSGraphicsContext.restoreGraphicsState()

        if phase == .running {
            text("\(score)", NSPoint(x: b.maxX - 10, y: b.midY + 5), mid, .white, .right)
            text("● \(coins)", NSPoint(x: b.maxX - 10, y: b.midY - 6), small, .systemYellow, .right)
            if jumpsLeft == 1, y > ground {
                text("tap again: double jump", NSPoint(x: playerX + 18, y: 26), small, NSColor.white.withAlphaComponent(0.35))
            }
        }
        drawIdle(title: "DASH", color: .systemCyan,
                 hint: "tap to jump  ·  tap again mid-air to double jump  ·  stay low under purple bars")
    }
}
