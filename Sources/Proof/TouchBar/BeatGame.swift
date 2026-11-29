import AppKit

/// BEAT: notes slide in from the right on the beat. Tap anywhere as each one crosses the ring.
/// Perfect, good or miss by timing; streaks build a multiplier; five misses and the song's over.
/// The tempo climbs as you go.
final class BeatGame: ArcadeGameView {
    private struct Note { let time: Double; var hit = false; let accent: Bool }
    private struct Judge { let text: String; let color: NSColor; let at: Double }

    private let hitX = 96.0
    private let speed = 240.0                  // points per second
    private let perfect = 0.05, good = 0.11    // seconds either side

    private var songTime = 0.0
    private var bpm = 96.0
    private var nextBeat = 2.0                 // first note two seconds in
    private var beatIndex = 0
    private var notes: [Note] = []
    private var combo = 0
    private var misses = 0
    private var judge: Judge?
    private var lastPulse = -1.0
    private var particles = Particles()
    private let tick = NSSound(named: NSSound.Name("Tink"))
    private let hitSound = NSSound(named: NSSound.Name("Pop"))

    private let maxMisses = 5

    init() {
        super.init(key: "beat")
        tick?.volume = 0.12
        hitSound?.volume = 0.25
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var multiplier: Int { min(4, 1 + combo / 10) }

    override func resetGame() {
        songTime = 0
        bpm = 96
        nextBeat = 2
        beatIndex = 0
        notes = []
        combo = 0
        misses = 0
        judge = nil
        lastPulse = -1
    }

    /// Writes notes a few beats ahead: mostly quarters, some eighths and rests, harder as it speeds up.
    private func schedule() {
        let lookahead = Double(bounds.width) / speed + 0.5
        while nextBeat < songTime + lookahead {
            let interval = 60 / bpm
            let bar = beatIndex % 4
            let r = Double.random(in: 0...1)
            let level = min(1, songTime / 90)
            if bar == 0 || r > 0.18 - level * 0.1 {
                notes.append(Note(time: nextBeat, accent: bar == 0))
            }
            if r < 0.15 + level * 0.25, bar != 3 {
                notes.append(Note(time: nextBeat + interval / 2, accent: false))   // an eighth
            }
            nextBeat += interval
            beatIndex += 1
            if beatIndex % 16 == 0 { bpm = min(156, bpm + 6) }
        }
    }

    override func stepGame(_ dt: Double) {
        particles.step(dt, gravity: -30)
        guard phase == .running else { return }
        songTime += dt
        schedule()
        // Metronome on the beat.
        let interval = 60 / bpm
        let beat = floor((songTime - 2) / interval)
        if songTime >= 2, beat != lastPulse {
            lastPulse = beat
            tick?.stop()
            tick?.play()
        }
        // Notes that slid past.
        for i in notes.indices where !notes[i].hit && songTime - notes[i].time > good {
            notes[i].hit = true
            miss()
        }
        notes.removeAll { songTime - $0.time > 1 }
        score = max(score, 0)
    }

    private func miss() {
        combo = 0
        misses += 1
        judge = Judge(text: "MISS", color: .systemRed, at: clock)
        if misses >= maxMisses { endGame() }
    }

    override func touchDown(at p: NSPoint) {
        guard let i = notes.indices.filter({ !notes[$0].hit }).min(by: { abs(notes[$0].time - songTime) < abs(notes[$1].time - songTime) }) else { return }
        let off = abs(notes[i].time - songTime)
        guard off <= good * 1.6 else {
            // Nowhere near a note: breaks the streak, doesn't cost a life.
            combo = 0
            judge = Judge(text: "early", color: NSColor.white.withAlphaComponent(0.6), at: clock)
            return
        }
        notes[i].hit = true
        if off <= perfect {
            combo += 1
            score += 100 * multiplier
            judge = Judge(text: "PERFECT", color: .systemYellow, at: clock)
            particles.burst(at: hitX, 15, color: .systemYellow, count: 14, speed: 110, size: 2)
        } else if off <= good {
            combo += 1
            score += 50 * multiplier
            judge = Judge(text: "good", color: .systemTeal, at: clock)
            particles.burst(at: hitX, 15, color: .systemTeal, count: 8, speed: 80, size: 1.8)
        } else {
            miss()
            return
        }
        hitSound?.stop()
        hitSound?.play()
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        background(NSColor(calibratedRed: 0.09, green: 0.03, blue: 0.16, alpha: 1), NSColor(calibratedRed: 0.02, green: 0.0, blue: 0.05, alpha: 1))

        // Beat pulse: the whole lane breathes on each beat.
        let interval = 60 / bpm
        let sinceBeat = songTime >= 2 ? (songTime - 2).truncatingRemainder(dividingBy: interval) : interval
        let pulse = phase == .running ? CGFloat(max(0, 1 - sinceBeat / 0.18)) : 0

        // Lane.
        NSColor.white.withAlphaComponent(0.08 + 0.06 * pulse).setFill()
        NSRect(x: hitX, y: b.midY - 0.75, width: Double(b.width) - hitX, height: 1.5).fill()
        // Beat lines scrolling in.
        if phase == .running {
            var t = 2 + ceil((songTime - 2) / interval) * interval
            while hitX + (t - songTime) * speed < Double(b.width) {
                let x = hitX + (t - songTime) * speed
                NSColor.white.withAlphaComponent(0.07).setFill()
                NSRect(x: x, y: 4, width: 1, height: Double(b.height) - 8).fill()
                t += interval
            }
        }

        // Hit ring.
        let ring = NSRect(x: hitX - 11, y: Double(b.midY) - 11, width: 22, height: 22)
        NSGraphicsContext.saveGraphicsState()
        let glowShadow = NSShadow()
        glowShadow.shadowColor = NSColor.systemPink.withAlphaComponent(0.6 + 0.4 * pulse)
        glowShadow.shadowBlurRadius = 6 + 6 * pulse
        glowShadow.set()
        let ringPath = NSBezierPath(ovalIn: ring.insetBy(dx: -pulse * 1.5, dy: -pulse * 1.5))
        ringPath.lineWidth = 2
        NSColor.systemPink.setStroke()
        ringPath.stroke()
        NSGraphicsContext.restoreGraphicsState()

        // Notes.
        for n in notes where !n.hit {
            let x = hitX + (n.time - songTime) * speed
            guard x < Double(b.width) + 10 else { continue }
            let s: Double = n.accent ? 7 : 5.5
            let p = NSBezierPath()
            p.move(to: NSPoint(x: x, y: Double(b.midY) + s))
            p.line(to: NSPoint(x: x + s, y: Double(b.midY)))
            p.line(to: NSPoint(x: x, y: Double(b.midY) - s))
            p.line(to: NSPoint(x: x - s, y: Double(b.midY)))
            p.close()
            NSGraphicsContext.saveGraphicsState()
            let sh = NSShadow()
            sh.shadowColor = (n.accent ? NSColor.systemYellow : NSColor.systemCyan).withAlphaComponent(0.8)
            sh.shadowBlurRadius = 5
            sh.set()
            (n.accent ? NSColor.systemYellow : NSColor.systemCyan).setFill()
            p.fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        particles.draw()

        if phase == .running {
            if let j = judge, clock - j.at < 0.6 {
                text(j.text, NSPoint(x: hitX, y: 25), Self.font(9, .heavy), j.color.withAlphaComponent(CGFloat(1 - (clock - j.at) / 0.6)), .center)
            }
            // Lives as small dots, then score and streak on the right.
            for i in 0..<maxMisses {
                (i < maxMisses - misses ? NSColor.systemPink : NSColor.white.withAlphaComponent(0.2)).setFill()
                NSBezierPath(ovalIn: NSRect(x: Double(Self.quitInset) + 6 + Double(i) * 8, y: Double(b.midY) - 2.5, width: 5, height: 5)).fill()
            }
            text("\(score)", NSPoint(x: b.maxX - 10, y: b.midY + 5), mid, .white, .right)
            text(multiplier > 1 ? "×\(multiplier) · \(combo) streak" : "\(Int(bpm)) bpm", NSPoint(x: b.maxX - 10, y: b.midY - 6), small,
                 multiplier > 1 ? .systemYellow : NSColor.white.withAlphaComponent(0.5), .right)
        }
        drawIdle(title: "BEAT", color: .systemPink,
                 hint: "tap anywhere as each note crosses the pink ring  ·  streaks multiply  ·  5 misses ends it")
    }
}
