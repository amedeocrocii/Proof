import AppKit

/// REACT: wait for green, then tap as fast as you can. Five rounds; tap early and that round
/// counts as a foul (300 ms). Your score is the average; best is the lowest average.
final class ReactGame: ArcadeGameView {
    private enum Step { case waiting(until: Double), go(at: Double), result(ms: Int, early: Bool, at: Double) }

    private let rounds = 5
    private var step: Step = .waiting(until: 0)
    private var times: [Int] = []
    private var fouls = 0
    private var particles = Particles()

    init() { super.init(key: "react") }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Lower is better here, so the stored best is kept as 1000 − average.
    private var average: Int { times.isEmpty ? 0 : times.reduce(0, +) / times.count }
    override var bestText: String { best > 0 ? "\(1000 - best) ms" : "-" }
    override var resultText: String? { "avg \(average) ms · \(rating)" }

    private var rating: String {
        switch average {
        case ..<190: return "inhuman"
        case ..<230: return "pro gamer"
        case ..<270: return "sharp"
        case ..<330: return "solid"
        default: return "more coffee"
        }
    }

    override func resetGame() {
        times = []
        fouls = 0
        armNext()
    }

    private func armNext() {
        step = .waiting(until: clock + Double.random(in: 1.3...3.6))
    }

    override func stepGame(_ dt: Double) {
        particles.step(dt, gravity: -40)
        guard phase == .running else { return }
        switch step {
        case .waiting(let until):
            if clock >= until { step = .go(at: clock) }
        case .go(let at):
            if clock - at > 1.5 { record(1500, early: false) }   // asleep
        case .result(_, _, let at):
            if clock - at > 1.1 {
                if times.count >= rounds {
                    score = max(1, 1000 - average)
                    endGame()
                } else {
                    armNext()
                }
            }
        }
    }

    override func touchDown(at p: NSPoint) {
        switch step {
        case .waiting:
            fouls += 1
            record(300, early: true)
        case .go(let at):
            record(Int(((clock - at) * 1000).rounded()), early: false)
            particles.burst(at: Double(p.x), Double(p.y), color: .systemGreen, count: 14, speed: 100, size: 2)
        case .result:
            break
        }
    }

    private func record(_ ms: Int, early: Bool) {
        times.append(ms)
        step = .result(ms: ms, early: early, at: clock)
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let y = b.midY
        switch (phase, step) {
        case (.running, .waiting):
            let pulse = 0.5 + 0.5 * sin(clock * 3)
            background(NSColor(calibratedRed: 0.45 + 0.08 * pulse, green: 0.06, blue: 0.08, alpha: 1),
                       NSColor(calibratedRed: 0.18, green: 0.02, blue: 0.03, alpha: 1))
            text("wait for green…", NSPoint(x: b.midX, y: y), Self.font(13, .heavy), NSColor.white.withAlphaComponent(0.85), .center, kern: 1)
        case (.running, .go):
            background(NSColor(calibratedRed: 0.1, green: 0.85, blue: 0.35, alpha: 1), NSColor(calibratedRed: 0.02, green: 0.5, blue: 0.2, alpha: 1))
            text("TAP!", NSPoint(x: b.midX, y: y), Self.font(16, .black), .white, .center, kern: 3)
        case (.running, .result(let ms, let early, _)):
            background(NSColor(calibratedWhite: 0.1, alpha: 1), NSColor(calibratedWhite: 0.03, alpha: 1))
            if early {
                text("too soon · +300 ms", NSPoint(x: b.midX, y: y), Self.font(13, .heavy), .systemOrange, .center)
            } else {
                let color: NSColor = ms < 230 ? .systemGreen : ms < 300 ? .systemYellow : .systemOrange
                text("\(ms) ms", NSPoint(x: b.midX, y: y), Self.font(15, .black), color, .center)
            }
        default:
            background(NSColor(calibratedWhite: 0.1, alpha: 1), NSColor(calibratedWhite: 0.03, alpha: 1))
        }

        // Round results on the right.
        if phase == .running {
            var x = b.maxX - 10
            for i in (0..<rounds).reversed() {
                let r = NSRect(x: x - 26, y: y - 7, width: 26, height: 14)
                if i < times.count {
                    let ms = times[i]
                    (ms < 230 ? NSColor.systemGreen : ms < 300 ? NSColor.systemYellow : NSColor.systemOrange).withAlphaComponent(0.85).setFill()
                    NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
                    text("\(ms)", NSPoint(x: r.midX, y: r.midY), Self.font(8, .bold), .black, .center)
                } else {
                    NSColor.white.withAlphaComponent(0.12).setFill()
                    NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
                }
                x -= 30
            }
            text("round \(min(rounds, times.count + 1))/\(rounds)", NSPoint(x: Self.quitInset + 8, y: y), small, NSColor.white.withAlphaComponent(0.7))
        }
        particles.draw()
        drawIdle(title: "REACT", color: .systemGreen,
                 hint: "the bar turns green after a random wait: tap as fast as you can  ·  5 rounds  ·  early taps cost 300 ms")
    }
}
