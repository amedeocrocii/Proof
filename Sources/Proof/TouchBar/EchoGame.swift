import AppKit

/// ECHO: six pads light up in a pattern, each with its own sound. Play it back. Every round adds
/// one more step and plays a little faster. One wrong pad and it's over.
final class EchoGame: ArcadeGameView {
    private enum Turn { case watching, playing, between }

    private let hues: [Double] = [0.0, 0.08, 0.15, 0.36, 0.58, 0.78]
    private let sounds = ["Tink", "Pop", "Morse", "Purr", "Ping", "Glass"]
    private let hudWidth = 86.0

    private var sequence: [Int] = []
    private var turn: Turn = .between
    private var showIndex = 0
    private var stepTimer = 0.0
    private var inputIndex = 0
    private var lit: [Double] = Array(repeating: 0, count: 6)   // glow per pad, fades out
    private var wrongPad: Int?
    private var particles = Particles()

    init() { super.init(key: "echo") }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func resetGame() {
        sequence = [Int.random(in: 0..<6)]
        turn = .between
        stepTimer = 0.7
        showIndex = 0
        inputIndex = 0
        wrongPad = nil
        lit = Array(repeating: 0, count: 6)
    }

    private var stepLength: Double { max(0.24, 0.5 - Double(sequence.count) * 0.018) }

    private func padRect(_ i: Int) -> NSRect {
        let gap = 5.0
        let inset = Double(ArcadeGameView.quitInset) + 4
        let area = Double(bounds.width) - hudWidth - inset
        let w = (area - gap * 5) / 6
        return NSRect(x: inset + Double(i) * (w + gap), y: 3, width: w, height: Double(bounds.height) - 6)
    }

    private func flashPad(_ i: Int) {
        lit[i] = 1
        if let s = NSSound(named: NSSound.Name(sounds[i])) {
            s.stop()
            s.volume = 0.35
            s.play()
        }
    }

    override func stepGame(_ dt: Double) {
        particles.step(dt, gravity: -40)
        for i in lit.indices { lit[i] = max(0, lit[i] - dt * 3.2) }

        guard phase == .running else {
            // Start screen: pads ripple softly.
            if phase == .ready {
                let i = Int(clock * 3) % 6
                lit[i] = max(lit[i], 0.35)
            }
            return
        }
        switch turn {
        case .between:
            stepTimer -= dt
            if stepTimer <= 0 {
                turn = .watching
                showIndex = 0
                stepTimer = 0
            }
        case .watching:
            stepTimer -= dt
            if stepTimer <= 0 {
                if showIndex < sequence.count {
                    flashPad(sequence[showIndex])
                    showIndex += 1
                    stepTimer = stepLength
                } else {
                    turn = .playing
                    inputIndex = 0
                }
            }
        case .playing:
            break
        }
    }

    override func touchDown(at p: NSPoint) {
        guard turn == .playing, let i = (0..<6).first(where: { padRect($0).insetBy(dx: -2.5, dy: -4).contains(p) }) else { return }
        flashPad(i)
        if sequence[inputIndex] == i {
            inputIndex += 1
            if inputIndex == sequence.count {
                score = sequence.count
                let r = padRect(i)
                particles.burst(at: Double(r.midX), Double(r.midY), color: Self.hsb(hues[i]), count: 14, speed: 80, size: 1.8)
                sequence.append(Int.random(in: 0..<6))
                turn = .between
                stepTimer = 0.75
            }
        } else {
            wrongPad = i
            NSSound(named: NSSound.Name("Basso"))?.play()
            for k in lit.indices { lit[k] = 0.8 }
            endGame()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        background(NSColor(calibratedWhite: 0.07, alpha: 1), NSColor(calibratedWhite: 0.02, alpha: 1))

        for i in 0..<6 {
            let r = padRect(i)
            let color = Self.hsb(hues[i], 0.75, 1)
            let glowAmount = CGFloat(lit[i])
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            color.withAlphaComponent(0.18 + 0.75 * glowAmount).setFill()
            if glowAmount > 0.05 {
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = color.withAlphaComponent(glowAmount)
                shadow.shadowBlurRadius = 10 * glowAmount
                shadow.set()
                path.fill()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                path.fill()
            }
            (wrongPad == i ? NSColor.systemRed : color.withAlphaComponent(0.55)).setStroke()
            path.lineWidth = wrongPad == i ? 2 : 0.75
            path.stroke()
        }

        particles.draw()

        // HUD on the right: round number and whose turn it is.
        let hx = b.maxX - CGFloat(hudWidth) / 2
        if phase == .running {
            text("\(sequence.count)", NSPoint(x: hx, y: b.midY + 5), big, .white, .center)
            let status: (String, NSColor) = turn == .playing
                ? ("your turn \(inputIndex)/\(sequence.count)", .systemGreen)
                : ("watch…", NSColor.white.withAlphaComponent(0.6))
            text(status.0, NSPoint(x: hx, y: b.midY - 7), small, status.1, .center)
        }
        drawIdle(title: "ECHO", color: .systemPurple,
                 hint: "watch the pads light up  ·  play the pattern back  ·  one more step each round", scoreLabel: "steps")
    }
}
