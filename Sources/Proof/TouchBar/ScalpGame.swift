import AppKit

/// SCALP: a 60-second futures scalping game on the Touch Bar.
///
/// A live price line runs across the bar. Tap the right side to BUY one MNQ, the left side to
/// SELL one, the middle (your P&L) to flatten. Taps stack: three BUYs is long 3 at your average
/// price (dashed line), a SELL then takes one off. Up to 10 contracts, $2 a point each, one tick
/// of slippage. Lose $1,000 (open plus closed) and the account is blown, like a prop daily loss limit.
/// The market switches between trends, chop and news spikes, so reading it pays.
final class ScalpGameView: NSView {
    enum Phase { case ready, running, over }

    private(set) var phase: Phase = .ready
    var onPhaseChange: ((Phase) -> Void)?
    var idleChanged: (() -> Void)?
    var isIdle: Bool { phase != .running }

    // Contract and rules.
    private let pointValue = 2.0             // MNQ: $2 a point per contract
    private let maxContracts = 10
    private let lossLimit = -1000.0
    private let roundLength = 60.0
    private let tick = 0.25
    private let visibleSamples = 260          // about 9 seconds of price on screen
    private let zone: CGFloat = 0.3          // left and right 30% are SELL and BUY

    // Market: a continuous walk (smooth line); fills use the tick-rounded price.
    private var mid = 21_000.0
    private var price: Double { (mid / tick).rounded() * tick }
    private var history: [Double] = []
    private var drift = 0.0
    private var vol = 0.6
    private var regimeLeft = 3.0
    private var lo = 20_995.0, hi = 21_005.0

    // Account.
    private var contracts = 0                // + long, − short
    private var average = 0.0
    private var realized = 0.0
    private var closes = 0
    private var wins = 0
    private var maxHeld = 0
    private var timeLeft = 60.0

    private var lastTick = Date()
    private var timer: Timer?
    private var flash: (text: String, color: NSColor, at: Date)?
    private var headlineAt: Date?
    private var headlineUp = true
    private var endReason = ""
    private var overAt = Date.distantPast
    private var newBest = false
    private var pulse = 0.0

    private var best: Double? {
        get { UserDefaults.standard.object(forKey: "scalp.best") as? Double }
        set { UserDefaults.standard.set(newValue, forKey: "scalp.best") }
    }

    /// What the round would earn you at a prop firm.
    private var rank: String {
        switch realized {
        case ..<lossLimit: return "Back to the Combine"
        case ..<0: return "Red day"
        case ..<100: return "Scratch"
        case ..<300: return "Funded"
        case ..<600: return "Payout"
        default: return "Desk head"
        }
    }

    private var open: Double { Double(contracts) * (price - average) * pointValue }
    private var total: Double { realized + open }

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        seedMarket()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 2
    }

    /// Stops the clock when you leave the page (the round is paused, not lost).
    func pause() {
        timer?.invalidate()
        timer = nil
    }

    /// The page is on screen: the market trades (behind the start screen too) and a paused round carries on.
    func appear() {
        guard timer == nil else { return }
        lastTick = Date()
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advance() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: Market

    private func seedMarket() {
        mid = (Double.random(in: 20_400...21_600) / tick).rounded() * tick
        history = []
        for _ in 0..<(visibleSamples + 40) { step(1.0 / 30, quiet: true) }
        fitRange(instantly: true)
    }

    /// One frame of price: a trend, chop, or a news spike.
    private func step(_ dt: Double, quiet: Bool = false) {
        regimeLeft -= dt
        if regimeLeft <= 0 {
            let r = Double.random(in: 0...1)
            if r < 0.4 {
                drift = Double.random(in: 2...6) * (Bool.random() ? 1 : -1)
                vol = Double.random(in: 0.4...0.9)
            } else if r < 0.85 {
                drift = 0
                vol = Double.random(in: 0.8...1.6)
            } else {
                drift = Double.random(in: 14...24) * (Bool.random() ? 1 : -1)
                vol = 1.8
                if !quiet { headlineAt = Date(); headlineUp = drift > 0 }
            }
            regimeLeft = Double.random(in: 1.5...4.5)
        }
        let noise = Double.random(in: -1...1) + Double.random(in: -1...1)      // roughly bell-shaped
        mid += drift * dt + noise * vol * sqrt(dt) * 4
        history.append(mid)
        if history.count > 400 { history.removeFirst(history.count - 400) }
    }

    /// Eases the price scale toward what's on screen, so it never jumps.
    private func fitRange(instantly: Bool = false, dt: Double = 0) {
        let shown = history.suffix(visibleSamples)
        guard let mn = shown.min(), let mx = shown.max() else { return }
        let pad = max(1.5, (mx - mn) * 0.18)
        var tLo = mn - pad, tHi = mx + pad
        if tHi - tLo < 8 { let c = (tHi + tLo) / 2; tLo = c - 4; tHi = c + 4 }
        let k = instantly ? 1 : min(1, dt * 4)
        lo += (tLo - lo) * k
        hi += (tHi - hi) * k
    }

    private func advance() {
        let now = Date()
        let dt = min(0.1, now.timeIntervalSince(lastTick))
        lastTick = now
        step(dt)
        fitRange(dt: dt)
        pulse += dt
        if phase == .running {
            timeLeft -= dt
            if total <= lossLimit {
                finish("Account blown")
            } else if timeLeft <= 0 {
                finish("Time")
            }
        }
        needsDisplay = true
    }

    // MARK: Round

    private func start() {
        contracts = 0
        average = 0
        realized = 0
        closes = 0
        wins = 0
        maxHeld = 0
        timeLeft = roundLength
        endReason = ""
        newBest = false
        flash = ("GO", .systemYellow, Date())
        phase = .running
        onPhaseChange?(phase)
        idleChanged?()
        appear()
    }

    /// The ✕ on the left: flatten and end the round now.
    func quit() {
        guard phase == .running else { return }
        finish("Ended")
    }

    private func finish(_ why: String) {
        if contracts != 0 { flatten() }
        phase = .over
        overAt = Date()
        endReason = why
        if best == nil || realized > best! {
            newBest = best != nil || realized > 0
            best = realized
        }
        onPhaseChange?(phase)
        idleChanged?()
        needsDisplay = true
    }

    // MARK: Trading

    /// Fills one tick worse than the last price.
    private var slippage: Double { tick }

    /// One contract: +1 buys, -1 sells. Adds to the position or takes one off it.
    private func trade(_ side: Int) {
        let fill = price + Double(side) * slippage
        if contracts == 0 || (contracts > 0) == (side > 0) {
            guard abs(contracts) < maxContracts else {
                flash = ("MAX \(maxContracts)", .systemOrange, Date())
                return
            }
            let n = Double(abs(contracts))
            average = (average * n + fill) / (n + 1)
            contracts += side
            maxHeld = max(maxHeld, abs(contracts))
            flash = ("\(side > 0 ? "BUY" : "SELL") 1 @ \(fmt(fill))", side > 0 ? .systemGreen : .systemRed, Date())
        } else {
            let pnl = (fill - average) * Double(contracts.signum()) * pointValue
            realized += pnl
            contracts += side
            closes += 1
            if pnl > 0 { wins += 1 }
            if contracts == 0 { average = 0 }
            flash = ("\(side > 0 ? "COVER" : "SELL") 1 \(money(pnl))", pnl >= 0 ? .systemGreen : .systemRed, Date())
        }
    }

    private func flatten() {
        guard contracts != 0 else { return }
        let side = -contracts.signum()
        let fill = price + Double(side) * slippage
        let pnl = (fill - average) * Double(contracts) * pointValue
        realized += pnl
        closes += 1
        if pnl > 0 { wins += 1 }
        flash = ("FLAT \(money(pnl))", pnl >= 0 ? .systemGreen : .systemRed, Date())
        contracts = 0
        average = 0
    }

    override func touchesBegan(with event: NSEvent) {
        guard let t = event.touches(matching: .began, in: self).first else { return }
        let x = t.location(in: self).x / max(1, bounds.width)
        switch phase {
        case .ready:
            start()
        case .over:
            // Back to the rules screen first, every time; the next tap starts.
            if Date().timeIntervalSince(overAt) > 0.7 {
                phase = .ready
                onPhaseChange?(phase)
                idleChanged?()
            }
        case .running:
            if x > 1 - zone { trade(1) } else if x < zone { trade(-1) } else { flatten() }
        }
        needsDisplay = true
    }

    // MARK: Drawing

    private static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        if let d = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: d, size: size) { return f }
        return base
    }

    private let fSmall = ScalpGameView.font(9, .semibold)
    private let fMid = ScalpGameView.font(11, .semibold)
    private let fBig = ScalpGameView.font(12, .bold)

    private let green = NSColor(calibratedRed: 0.16, green: 0.82, blue: 0.53, alpha: 1)
    private let red = NSColor(calibratedRed: 0.96, green: 0.27, blue: 0.33, alpha: 1)

    /// Price axis tag on the right edge; the line stops before it.
    private var axisWidth: CGFloat { 50 }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSGradient(starting: NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.13, alpha: 1),
                   ending: NSColor(calibratedRed: 0.01, green: 0.01, blue: 0.03, alpha: 1))?.draw(in: b, angle: -90)

        NSColor.white.withAlphaComponent(0.045).setStroke()
        for f in [0.25, 0.5, 0.75] as [CGFloat] {
            let y = (b.minY + b.height * f).rounded() + 0.5
            let p = NSBezierPath()
            p.move(to: NSPoint(x: b.minX, y: y))
            p.line(to: NSPoint(x: b.maxX - axisWidth, y: y))
            p.lineWidth = 0.5
            p.stroke()
        }

        if phase == .running { drawZones(in: b) }
        drawLine(in: b)
        drawPriceTag(in: b)

        switch phase {
        case .ready: drawReady(in: b)
        case .running: drawHUD(in: b)
        case .over: drawOver(in: b)
        }
    }

    private func y(_ p: Double, _ b: NSRect) -> CGFloat {
        b.minY + 2 + (b.height - 4) * CGFloat((p - lo) / max(0.5, hi - lo))
    }

    /// The price as a smooth line with a fading fill under it and a glowing live dot.
    private func drawLine(in b: NSRect) {
        let shown = Array(history.suffix(visibleSamples))
        guard shown.count > 2, let first = shown.first, let last = shown.last else { return }
        let dim = phase != .running
        let color = (last >= first ? green : red)
        let right = b.width - axisWidth - 6
        let dx = right / CGFloat(shown.count - 1)

        let line = NSBezierPath()
        line.lineJoinStyle = .round
        line.lineCapStyle = .round
        for (i, p) in shown.enumerated() {
            let pt = NSPoint(x: CGFloat(i) * dx, y: y(p, b))
            if i == 0 { line.move(to: pt) } else { line.line(to: pt) }
        }
        if let area = line.copy() as? NSBezierPath {
            area.line(to: NSPoint(x: right, y: b.minY))
            area.line(to: NSPoint(x: 0, y: b.minY))
            area.close()
            NSGraphicsContext.saveGraphicsState()
            area.addClip()
            NSGradient(starting: color.withAlphaComponent(dim ? 0.12 : 0.3), ending: color.withAlphaComponent(0))?.draw(in: b, angle: -90)
            NSGraphicsContext.restoreGraphicsState()
        }
        color.withAlphaComponent(dim ? 0.45 : 1).setStroke()
        line.lineWidth = 1.5
        line.stroke()

        // Your average price.
        if contracts != 0, phase == .running {
            let scale = window?.backingScaleFactor ?? 2
            let ay = (y(average, b) * scale).rounded() / scale + 0.5 / scale
            let dash = NSBezierPath()
            dash.move(to: NSPoint(x: b.minX, y: ay))
            dash.line(to: NSPoint(x: right, y: ay))
            dash.setLineDash([4, 3], count: 2, phase: 0)
            (contracts > 0 ? green : red).withAlphaComponent(0.85).setStroke()
            dash.lineWidth = 1
            dash.stroke()
        }

        // Live price: a dot with a soft pulsing glow.
        let lp = NSPoint(x: right, y: y(last, b))
        let glow = 5 + 2 * CGFloat(abs(sin(pulse * 3)))
        color.withAlphaComponent(dim ? 0.12 : 0.3).setFill()
        NSBezierPath(ovalIn: NSRect(x: lp.x - glow, y: lp.y - glow, width: glow * 2, height: glow * 2)).fill()
        NSColor.white.withAlphaComponent(dim ? 0.6 : 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: lp.x - 2.5, y: lp.y - 2.5, width: 5, height: 5)).fill()
    }

    /// TradingView-style last-price tag on the right axis, colored by the visible move.
    private func drawPriceTag(in b: NSRect) {
        let shown = history.suffix(visibleSamples)
        guard let first = shown.first, let last = shown.last else { return }
        let color = (last >= first ? green : red).withAlphaComponent(phase == .running ? 1 : 0.5)
        let text = NSAttributedString(string: fmt(price), attributes: [.font: fSmall, .foregroundColor: NSColor.white])
        let s = text.size()
        let h = s.height + 2
        let yc = min(b.maxY - h / 2 - 1, max(b.minY + h / 2 + 1, y(price, b)))
        let r = NSRect(x: b.maxX - axisWidth + 2, y: yc - h / 2, width: axisWidth - 4, height: h)
        color.setFill()
        NSBezierPath(roundedRect: r, xRadius: 3, yRadius: 3).fill()
        text.draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2))
    }

    /// SELL on the left, BUY on the right: color washes that get stronger the more you hold that way.
    private func drawZones(in b: NSRect) {
        let w = b.width * zone
        let heldShort = contracts < 0 ? CGFloat(-contracts) / CGFloat(maxContracts) : 0
        let heldLong = contracts > 0 ? CGFloat(contracts) / CGFloat(maxContracts) : 0
        NSGradient(starting: red.withAlphaComponent(0.14 + 0.3 * heldShort), ending: .clear)?
            .draw(in: NSRect(x: b.minX, y: b.minY, width: w, height: b.height), angle: 0)
        NSGradient(starting: green.withAlphaComponent(0.14 + 0.3 * heldLong), ending: .clear)?
            .draw(in: NSRect(x: b.maxX - axisWidth - w, y: b.minY, width: w, height: b.height), angle: 180)
    }

    private func drawHUD(in b: NSRect) {
        pill("SELL", at: NSPoint(x: b.minX + ArcadeGameView.quitInset + 2, y: b.midY), font: fMid, text: .white,
             fill: red.withAlphaComponent(contracts < 0 ? 0.95 : 0.65), anchor: .left)
        pill("BUY", at: NSPoint(x: b.maxX - axisWidth - 4, y: b.midY), font: fMid, text: .white,
             fill: green.withAlphaComponent(contracts > 0 ? 0.95 : 0.65), anchor: .right)

        // Center: P&L (tap = flatten), with your position or the last fill under it.
        let pnlColor = total >= 0 ? green : red
        pill(money(total), at: NSPoint(x: b.midX, y: b.midY + 5.5), font: fBig, text: pnlColor,
             fill: NSColor.black.withAlphaComponent(0.6), anchor: .center, stroke: pnlColor.withAlphaComponent(0.55))
        if let f = flash, Date().timeIntervalSince(f.at) < 1.0 {
            label(f.text, at: NSPoint(x: b.midX, y: b.minY + 1), font: fSmall, color: f.color, anchor: .center)
        } else {
            let pos = contracts == 0 ? "FLAT · tap a side"
                : "\(contracts > 0 ? "LONG" : "SHORT") \(abs(contracts)) @ \(fmt(average)) · tap = flat"
            label(pos, at: NSPoint(x: b.midX, y: b.minY + 1), font: fSmall, color: NSColor.white.withAlphaComponent(0.65), anchor: .center)
        }

        // Clock: a pill left of center, plus a bar along the bottom edge.
        let secs = Int(max(0, timeLeft).rounded(.up))
        let late = timeLeft < 10
        let clockColor: NSColor = late ? .systemOrange : .white
        let blink = late && Int(pulse * 2) % 2 == 0
        pill(String(format: "%d:%02d", secs / 60, secs % 60), at: NSPoint(x: b.width * zone + 6, y: b.midY), font: fMid,
             text: clockColor, fill: (late ? NSColor.systemOrange : NSColor.white).withAlphaComponent(blink ? 0.3 : 0.12),
             anchor: .left, symbol: "timer")
        let frac = CGFloat(max(0, timeLeft) / roundLength)
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSRect(x: b.minX, y: b.minY, width: b.width - axisWidth, height: 1.5).fill()
        (late ? NSColor.systemOrange : NSColor.systemYellow).setFill()
        NSRect(x: b.minX, y: b.minY, width: (b.width - axisWidth) * frac, height: 1.5).fill()

        // Headline: right of center, for a moment.
        if let h = headlineAt, Date().timeIntervalSince(h) < 1.8 {
            pill(headlineUp ? "HEADLINE ↑" : "HEADLINE ↓", at: NSPoint(x: b.maxX - axisWidth - 52, y: b.midY),
                 font: fSmall, text: .black, fill: .systemOrange, anchor: .right, symbol: "bolt.fill")
        }
    }

    private func drawReady(in b: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill()
        b.fill()
        let title = NSAttributedString(string: "SCALP", attributes: [
            .font: Self.font(14, .heavy), .foregroundColor: NSColor.systemYellow, .kern: 2,
        ])
        let ts = title.size()
        let sub = NSAttributedString(
            string: "Tap to start  ·  left SELL 1  ·  right BUY 1  ·  taps stack  ·  middle FLAT  ·  −$1k limit",
            attributes: [.font: fSmall, .foregroundColor: NSColor.white.withAlphaComponent(0.8)])
        let ss = sub.size()
        let gap: CGFloat = 12
        let inset = ArcadeGameView.chipInset
        let x0 = inset + max(4, (b.width - axisWidth - inset - ts.width - gap - ss.width) / 2)
        title.draw(at: NSPoint(x: x0, y: b.midY - ts.height / 2))
        sub.draw(at: NSPoint(x: x0 + ts.width + gap, y: b.midY - ss.height / 2))
    }

    private func drawOver(in b: NSRect) {
        NSColor.black.withAlphaComponent(0.55).setFill()
        b.fill()
        let blown = endReason == "Account blown"
        let rate = closes == 0 ? "–" : "\(Int((Double(wins) / Double(closes) * 100).rounded()))%"
        let pnlColor = realized >= 0 ? green : red

        var x = b.minX + ArcadeGameView.chipInset + 6
        x = run(rank.uppercased(), x: x, b: b, font: Self.font(12, .heavy), color: blown ? red : .systemYellow) + 12
        x = pillAt(money(realized), x: x, b: b, font: fBig, text: pnlColor, fill: pnlColor.withAlphaComponent(0.18)) + 12
        x = run("\(closes) exits · \(rate) green · max \(maxHeld)", x: x, b: b, font: fSmall,
                color: NSColor.white.withAlphaComponent(0.7)) + 12
        if newBest {
            _ = pillAt("NEW BEST", x: x, b: b, font: fSmall, text: .black, fill: .systemYellow)
        } else if let best {
            _ = run("best \(money(best))", x: x, b: b, font: fSmall, color: NSColor.white.withAlphaComponent(0.5))
        }
        label(blown ? "Blown · tap to continue" : "Tap to continue", at: NSPoint(x: b.maxX - axisWidth - 6, y: b.midY - 5),
              font: fSmall, color: NSColor.white.withAlphaComponent(0.85), anchor: .right)
    }

    // MARK: Text helpers

    private enum Anchor { case left, center, right }

    private func label(_ s: String, at p: NSPoint, font: NSFont, color: NSColor, anchor: Anchor) {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
        let w = a.size().width
        let x: CGFloat = anchor == .left ? p.x : anchor == .center ? p.x - w / 2 : p.x - w
        a.draw(at: NSPoint(x: x, y: p.y))
    }

    /// A rounded capsule with text (and an optional SF Symbol), vertically centered on `at.y`.
    private func pill(_ s: String, at p: NSPoint, font: NSFont, text: NSColor, fill: NSColor, anchor: Anchor,
                      stroke: NSColor? = nil, symbol: String? = nil) {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: text])
        let size = a.size()
        var icon: NSImage?
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font.pointSize - 1, weight: .semibold)) {
            icon = NSImage(size: img.size, flipped: false) { r in
                img.draw(in: r)
                text.set()
                r.fill(using: .sourceAtop)
                return true
            }
        }
        let iconW = icon.map { $0.size.width + 3 } ?? 0
        let w = size.width + iconW + 14, h = min(bounds.height - 4, size.height + 4)
        let x: CGFloat = anchor == .left ? p.x : anchor == .center ? p.x - w / 2 : p.x - w
        let r = NSRect(x: x, y: p.y - h / 2, width: w, height: h)
        let path = NSBezierPath(roundedRect: r, xRadius: h / 2, yRadius: h / 2)
        fill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.lineWidth = 1
            path.stroke()
        }
        if let icon {
            icon.draw(in: NSRect(x: r.minX + 7, y: r.midY - icon.size.height / 2, width: icon.size.width, height: icon.size.height))
        }
        a.draw(at: NSPoint(x: r.minX + 7 + iconW, y: r.midY - size.height / 2))
    }

    private func pillAt(_ s: String, x: CGFloat, b: NSRect, font: NSFont, text: NSColor, fill: NSColor) -> CGFloat {
        let w = NSAttributedString(string: s, attributes: [.font: font]).size().width + 14
        pill(s, at: NSPoint(x: x, y: b.midY), font: font, text: text, fill: fill, anchor: .left)
        return x + w
    }

    private func run(_ s: String, x: CGFloat, b: NSRect, font: NSFont, color: NSColor) -> CGFloat {
        let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
        let size = a.size()
        a.draw(at: NSPoint(x: x, y: b.midY - size.height / 2))
        return x + size.width
    }

    private func fmt(_ p: Double) -> String { String(format: "%.2f", p) }

    private func money(_ v: Double) -> String {
        let sign = v >= 0 ? "+" : "−"
        let n = Int(abs(v).rounded())
        let s = n >= 1000 ? String(format: "%d,%03d", n / 1000, n % 1000) : "\(n)"
        return "\(sign)$\(s)"
    }
}
