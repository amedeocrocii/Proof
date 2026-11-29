import AppKit

/// STACK: a block slides back and forth over the tower. Tap to drop it; whatever hangs over the
/// edge is cut off and falls. Land three perfect drops in a row and the block grows back a bit.
/// It speeds up every layer. Miss completely and it's over.
final class StackGame: ArcadeGameView {
    private struct Layer { var x, w: Double; let hue: Double }
    private struct Chunk { var x, w, y, vy: Double; let hue: Double; var age: Double }

    private let rowHeight = 5.0
    private let startWidth = 260.0
    private let margin = Double(ArcadeGameView.quitInset) + 6

    private var layers: [Layer] = []
    private var movingX = 0.0
    private var movingW = 260.0
    private var dir = 1.0
    private var speed = 170.0
    private var streak = 0
    private var chunks: [Chunk] = []
    private var scrollOffset = 0.0          // eases the tower down after each drop
    private var flash: (text: String, at: Double)?
    private var particles = Particles()
    private var baseHue = Double.random(in: 0...1)

    init() {
        super.init(key: "stack")
        resetGame()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var width: Double { max(300, Double(bounds.width)) }

    override func resetGame() {
        baseHue = Double.random(in: 0...1)
        let w = width
        layers = [Layer(x: (w - startWidth) / 2, w: startWidth, hue: baseHue)]
        movingW = startWidth
        movingX = margin
        dir = 1
        speed = 170
        streak = 0
        chunks = []
        scrollOffset = 0
        flash = nil
    }

    private func hue(_ i: Int) -> Double { baseHue + Double(i) * 0.04 }

    private let shownRows = 4

    /// Bottom of the drawn tower: one extra row below while the tower is scrolling down.
    private var drawBase: (y: Double, rows: [Layer]) {
        let rows = Array(layers.suffix(shownRows + 1))
        let extra = rows.count > shownRows ? 1.0 : 0
        return (2 + scrollOffset - extra * rowHeight, rows)
    }

    private var movingY: Double {
        let d = drawBase
        return d.y + Double(d.rows.count) * rowHeight + 1
    }

    override func stepGame(_ dt: Double) {
        // The view had no width yet when it was made: center the base once it does.
        if phase == .ready, layers.count == 1 { layers[0].x = (width - startWidth) / 2 }
        particles.step(dt)
        scrollOffset = max(0, scrollOffset - dt * 30)
        for i in chunks.indices {
            chunks[i].vy -= 260 * dt
            chunks[i].y += chunks[i].vy * dt
            chunks[i].age += dt
        }
        chunks.removeAll { $0.y < -20 }

        // The block keeps sliding on the start screen too.
        let lo = margin, hi = width - margin - movingW
        movingX += dir * (phase == .running ? speed : 90) * dt
        if movingX >= hi { movingX = hi; dir = -1 }
        if movingX <= lo { movingX = lo; dir = 1 }
    }

    override func touchDown(at p: NSPoint) {
        guard let top = layers.last else { return }
        let left = max(movingX, top.x), right = min(movingX + movingW, top.x + top.w)
        let overlap = right - left
        let rowY = movingY
        if overlap <= 0 {
            chunks.append(Chunk(x: movingX, w: movingW, y: rowY, vy: 0, hue: hue(layers.count), age: 0))
            endGame()
            return
        }
        var newX = left, newW = overlap
        if abs(movingX - top.x) <= 3 {
            // Perfect: snap, and grow back after a streak.
            newX = top.x
            newW = top.w
            streak += 1
            if streak >= 3 {
                let grow = min(12, startWidth - newW)
                newX -= grow / 2
                newW += grow
            }
            flash = (streak >= 3 ? "PERFECT ×\(streak)" : "PERFECT", clock)
            particles.burst(at: newX + newW / 2, rowY + 2, color: .white, count: 10, speed: 70, size: 1.5)
            score += streak >= 3 ? 2 : 1
        } else {
            streak = 0
            // The overhang falls off.
            if movingX < top.x {
                chunks.append(Chunk(x: movingX, w: top.x - movingX, y: rowY, vy: 0, hue: hue(layers.count), age: 0))
            } else {
                chunks.append(Chunk(x: right, w: movingX + movingW - right, y: rowY, vy: 0, hue: hue(layers.count), age: 0))
            }
            score += 1
        }
        layers.append(Layer(x: newX, w: newW, hue: hue(layers.count)))
        if layers.count > 60 { layers.removeFirst(layers.count - 60) }
        if layers.count > shownRows { scrollOffset += rowHeight }
        movingW = newW
        speed = min(520, speed + 9)
        // Next block comes in from the side the last one was heading away from.
        if dir > 0 { movingX = width - margin - movingW; dir = -1 } else { movingX = margin; dir = 1 }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let h = hue(layers.count)
        background(Self.hsb(h, 0.55, 0.22), Self.hsb(h + 0.08, 0.6, 0.05))

        // Tower: the top 4 layers, plus the sliding block above them.
        let (baseY, visible) = drawBase
        for (i, l) in visible.enumerated() {
            let y = baseY + Double(i) * rowHeight
            let r = NSRect(x: l.x, y: y, width: l.w, height: rowHeight - 1)
            Self.hsb(l.hue, 0.6, 0.95).setFill()
            NSBezierPath(roundedRect: r, xRadius: 1.5, yRadius: 1.5).fill()
            NSColor.white.withAlphaComponent(0.25).setFill()
            NSRect(x: l.x + 1, y: y + rowHeight - 2, width: max(0, l.w - 2), height: 0.75).fill()
        }

        // Guides: where the top layer's edges are.
        if let top = layers.last, phase == .running {
            NSColor.white.withAlphaComponent(0.18).setFill()
            NSRect(x: top.x, y: 0, width: 0.75, height: Double(b.height)).fill()
            NSRect(x: top.x + top.w - 0.75, y: 0, width: 0.75, height: Double(b.height)).fill()
        }

        for c in chunks {
            Self.hsb(c.hue, 0.6, 0.95, max(0, 1 - c.age * 1.4)).setFill()
            NSBezierPath(roundedRect: NSRect(x: c.x, y: c.y, width: c.w, height: rowHeight - 1), xRadius: 1.5, yRadius: 1.5).fill()
        }

        if phase != .over {
            let y = movingY
            let r = NSRect(x: movingX, y: y, width: movingW, height: rowHeight)
            glow(r, Self.hsb(h, 0.55, 1), radius: 5)
            NSColor.white.withAlphaComponent(0.4).setFill()
            NSRect(x: movingX + 1, y: y + rowHeight - 1.5, width: max(0, movingW - 2), height: 0.75).fill()
        }

        particles.draw()

        if phase == .running {
            text("\(score)", NSPoint(x: b.maxX - 10, y: b.midY), big, .white, .right)
            if let f = flash, clock - f.at < 0.9 {
                text(f.text, NSPoint(x: b.maxX - 42, y: b.midY), small,
                     NSColor.white.withAlphaComponent(CGFloat(1 - (clock - f.at) / 0.9)), .right)
            }
        }
        drawIdle(title: "STACK", color: .systemOrange,
                 hint: "tap to drop the block  ·  the overhang falls off  ·  3 perfect drops grow it back", scoreLabel: "layers")
    }
}
