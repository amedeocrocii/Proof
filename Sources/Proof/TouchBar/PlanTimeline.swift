import AppKit

/// Colors for plan blocks, matching Desk's planner as closely as the bar allows.
enum PlanStyle {
    static func color(_ b: DayPlanner.Block) -> NSColor {
        switch b.kind {
        case .cls: return b.event?.color ?? NSColor(calibratedRed: 0.66, green: 0.56, blue: 1.0, alpha: 1)
        case .commute: return NSColor(calibratedWhite: 0.5, alpha: 1)
        case .lunch: return .systemOrange
        case .due: return .systemRed
        case .prep: return .systemTeal
        case .rest: return NSColor(calibratedWhite: 0.38, alpha: 1)
        case .deep: return .systemPurple
        case .practice: return .systemBlue
        case .admin: return NSColor(calibratedRed: 0.42, green: 0.52, blue: 0.68, alpha: 1)
        }
    }

    static func symbol(_ k: DayPlanner.Block.Kind) -> String {
        switch k {
        case .cls: return "graduationcap.fill"
        case .commute: return "tram.fill"
        case .lunch: return "fork.knife"
        case .due: return "flag.fill"
        case .prep: return "book.fill"
        case .rest: return "cup.and.saucer.fill"
        case .deep: return "brain.head.profile"
        case .practice: return "pencil.and.list.clipboard"
        case .admin: return "tray.full.fill"
        }
    }

    /// What a block is about: the task in it, else its own title.
    static func title(_ b: DayPlanner.Block) -> String { b.task?.title ?? b.title }

    static func length(_ m: Int) -> String {
        m < 60 ? "\(m)m" : (m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h \(m % 60)m")
    }
}

/// Left of the timeline: which day, and a one-line summary. Tap to flip between today and tomorrow.
/// Tapping a block in the timeline shows that block here for a few seconds.
final class PlanSummaryView: TouchWidget {
    var plan: DayPlanner.Plan? { didSet { needsDisplay = true } }
    var isToday = true { didSet { needsDisplay = true } }
    var onFlip: (() -> Void)?
    private(set) var focus: DayPlanner.Block?
    private var focusTimer: Timer?

    func show(_ b: DayPlanner.Block) {
        focus = b
        needsDisplay = true
        focusTimer?.invalidate()
        focusTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.focus = nil
                self?.needsDisplay = true
            }
        }
    }

    override func region(at p: NSPoint) -> Int? { 0 }
    override func tapped(_ region: Int) {
        if focus != nil { focus = nil; needsDisplay = true } else { onFlip?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        let bg = NSBezierPath(roundedRect: b.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)

        if let f = focus {
            let c = PlanStyle.color(f)
            NSGradient(starting: c.withAlphaComponent(0.55), ending: c.withAlphaComponent(0.15))?.draw(in: bg, angle: 0)
            TBDraw.draw(TBDraw.symbol(PlanStyle.symbol(f.kind), 9, .white), centeredAt: NSPoint(x: 13, y: b.midY + 5.5))
            let when = f.kind == .due ? DayPlanner.hm(f.start) : "\(DayPlanner.hm(f.start))–\(DayPlanner.hm(f.end))"
            TBDraw.line("\(f.kind.tag) · \(when)", at: NSPoint(x: 22, y: b.midY + 0.5), width: b.width - 26,
                        font: TBDraw.font(8, .heavy), color: NSColor.white.withAlphaComponent(0.85))
            let sub = f.task != nil ? f.task!.title : (f.detail.isEmpty ? f.title : "\(f.title) · \(f.detail)")
            TBDraw.line(sub, at: NSPoint(x: 6, y: b.midY - 12), width: b.width - 10, font: TBDraw.font(9.5, .semibold), color: .white)
            return
        }

        NSColor.white.withAlphaComponent(pressed != nil ? 0.16 : 0.08).setFill()
        bg.fill()
        let f = DateFormatter()
        f.dateFormat = "EEE d"
        let day = plan.map { f.string(from: $0.day) } ?? ""
        let head = NSAttributedString(string: isToday ? "TODAY" : "TOMORROW",
                                      attributes: [.font: TBDraw.font(9, .heavy), .foregroundColor: TBDraw.green, .kern: 0.8])
        head.draw(at: NSPoint(x: 8, y: b.midY + 0.5))
        let dayText = NSAttributedString(string: day, attributes: [.font: TBDraw.font(9, .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.6)])
        dayText.draw(at: NSPoint(x: 12 + head.size().width, y: b.midY + 0.5))
        TBDraw.draw(TBDraw.symbol("arrow.left.arrow.right", 7.5, NSColor.white.withAlphaComponent(0.45)), centeredAt: NSPoint(x: b.maxX - 10, y: b.midY + 6))

        guard let p = plan else { return }
        var parts: [String] = []
        if p.classCount > 0 { parts.append("\(p.classCount) class\(p.classCount == 1 ? "" : "es")") }
        if p.dueCount > 0 { parts.append("\(p.dueCount) due") }
        parts.append("\(PlanStyle.length(p.freeMinutes)) free")
        TBDraw.line(parts.joined(separator: " · "), at: NSPoint(x: 8, y: b.midY - 12), width: b.width - 12,
                    font: TBDraw.font(9.5, .semibold), color: .white)
    }
}

/// The day as a timeline you swipe with a finger: blocks sized by their length, colored by kind,
/// with the task Desk's planner put in them. Hour marks behind, a red line for now, flags for
/// due dates. Tap a block to see it in full on the left; tap a class with a link to join it.
final class PlanTimelineView: NSView {
    var plan: DayPlanner.Plan? {
        didSet {
            guard plan != oldValue else { return }
            let dayChanged = plan?.day != oldValue?.day
            if dayChanged || !placed { placeAtNow() }
            needsDisplay = true
        }
    }
    var isToday = true
    var onTap: ((DayPlanner.Block) -> Void)?

    private let perMinute: CGFloat = 1.55
    private var offset: CGFloat = 0            // content x shown at the view's left edge
    private var placed = false
    private var touchStart: (x: CGFloat, offset: CGFloat, time: TimeInterval)?
    private var samples: [(x: CGFloat, t: TimeInterval)] = []
    private var velocity: CGFloat = 0
    private var glide: Timer?
    private var clock: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clock?.invalidate()
        clock = nil
        guard window != nil else { glide?.invalidate(); return }
        // The now line moves; redraw twice a minute while on the bar.
        clock = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }

    // MARK: Geometry

    /// Minutes shown: from the earlier of the first block and the planner's day start, to the later end.
    private var range: (start: Int, end: Int) {
        guard let p = plan else { return (8 * 60, 23 * 60) }
        let s0 = min(p.blocks.first?.start ?? Int(p.settings.dayStart * 60), Int(p.settings.dayStart * 60))
        let e0 = max(p.blocks.map(\.end).max() ?? Int(p.settings.dayEnd * 60), Int(p.settings.dayEnd * 60))
        return (s0 / 60 * 60, min(24 * 60, (e0 + 59) / 60 * 60))
    }

    private var contentWidth: CGFloat { CGFloat(range.end - range.start) * perMinute + 16 }
    private func x(_ minute: Int) -> CGFloat { 8 + CGFloat(minute - range.start) * perMinute - offset }
    private var maxOffset: CGFloat { max(0, contentWidth - bounds.width) }

    private func clamp() { offset = max(0, min(maxOffset, offset)) }

    /// Today: now about a quarter in from the left. Tomorrow: the start of the day.
    func placeAtNow() {
        guard bounds.width > 0 else { return }
        placed = true
        if isToday {
            offset = CGFloat(DayPlanner.minutes(Date()) - range.start) * perMinute - bounds.width * 0.25
        } else if let first = plan?.blocks.first {
            offset = CGFloat(first.start - range.start) * perMinute - 20
        } else {
            offset = 0
        }
        clamp()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if !placed, plan != nil { placeAtNow() }
    }

    // MARK: Touch: swipe to scroll (with a little glide), tap to pick

    override func touchesBegan(with event: NSEvent) {
        guard let t = event.touches(matching: .began, in: self).first else { return }
        glide?.invalidate()
        let x = t.location(in: self).x
        touchStart = (x, offset, ProcessInfo.processInfo.systemUptime)
        samples = [(x, ProcessInfo.processInfo.systemUptime)]
    }

    override func touchesMoved(with event: NSEvent) {
        guard let start = touchStart, let t = event.touches(matching: .moved, in: self).first else { return }
        let x = t.location(in: self).x
        offset = start.offset - (x - start.x)
        clamp()
        samples.append((x, ProcessInfo.processInfo.systemUptime))
        if samples.count > 4 { samples.removeFirst() }
        needsDisplay = true
    }

    override func touchesEnded(with event: NSEvent) {
        defer { touchStart = nil }
        guard let start = touchStart, let t = event.touches(matching: .ended, in: self).first else { return }
        let p = t.location(in: self)
        if abs(p.x - start.x) < 6 {
            if let b = block(at: p) { onTap?(b) }
            return
        }
        if let first = samples.first, let last = samples.last, last.t > first.t {
            velocity = -(last.x - first.x) / CGFloat(last.t - first.t)
            startGlide()
        }
    }

    override func touchesCancelled(with event: NSEvent) { touchStart = nil }

    private func startGlide() {
        glide?.invalidate()
        guard abs(velocity) > 60 else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.offset += self.velocity / 60
                self.velocity *= 0.93
                let before = self.offset
                self.clamp()
                if abs(self.velocity) < 20 || self.offset != before { timer.invalidate() }
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(t, forMode: .common)
        glide = t
    }

    private func block(at p: NSPoint) -> DayPlanner.Block? {
        guard let blocks = plan?.blocks else { return nil }
        // Due flags first (they're thin), then the block under the finger.
        if let due = blocks.filter({ $0.kind == .due }).min(by: { abs(x($0.start) - p.x) < abs(x($1.start) - p.x) }),
           abs(x(due.start) - p.x) < 10 {
            return due
        }
        return blocks.first { $0.kind != .due && x($0.start) <= p.x && p.x <= x($0.end) }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSColor.white.withAlphaComponent(0.04).setFill()
        b.fill()
        let r = range
        let now = DayPlanner.minutes(Date())

        // Hour marks.
        var h = r.start
        while h <= r.end {
            let hx = x(h)
            if hx > -20, hx < b.maxX + 20 {
                NSColor.white.withAlphaComponent(0.07).setFill()
                NSRect(x: hx, y: 0, width: 0.5, height: b.height).fill()
                let label = NSAttributedString(string: String(format: "%02d", h / 60 % 24),
                                               attributes: [.font: TBDraw.font(7.5, .semibold), .foregroundColor: NSColor.white.withAlphaComponent(0.32)])
                label.draw(at: NSPoint(x: hx + 2, y: b.maxY - label.size().height - 1))
            }
            h += 60
        }

        guard let plan else {
            TBDraw.line("Working out your day…", at: NSPoint(x: 10, y: b.midY - 6), width: b.width - 20,
                        font: TBDraw.font(10, .medium), color: NSColor.white.withAlphaComponent(0.5))
            return
        }
        if plan.blocks.isEmpty {
            TBDraw.line("Nothing planned · no classes or tasks for this day", at: NSPoint(x: 10, y: b.midY - 6), width: b.width - 20,
                        font: TBDraw.font(10, .medium), color: NSColor.white.withAlphaComponent(0.55))
        }

        // Blocks.
        for blk in plan.blocks where blk.kind != .due {
            let x0 = x(blk.start), x1 = x(blk.end)
            guard x1 > -4, x0 < b.maxX + 4 else { continue }
            let rect = NSRect(x: x0 + 1, y: 2, width: max(3, x1 - x0 - 2), height: b.height - 4)
            let color = PlanStyle.color(blk)
            let past = isToday && blk.end <= now
            let current = isToday && blk.start <= now && now < blk.end
            let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
            let base: CGFloat = blk.kind == .rest || blk.kind == .commute ? 0.35 : 0.62
            NSGradient(starting: color.withAlphaComponent(past ? base * 0.4 : base),
                       ending: color.withAlphaComponent(past ? base * 0.25 : base * 0.6))?.draw(in: path, angle: -90)
            if current {
                // How far through it you are.
                let done = CGFloat(now - blk.start) / CGFloat(max(1, blk.end - blk.start))
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSColor.white.withAlphaComponent(0.16).setFill()
                NSRect(x: rect.minX, y: rect.minY, width: rect.width * done, height: rect.height).fill()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.white.withAlphaComponent(0.85).setStroke()
                path.lineWidth = 1.2
                path.stroke()
            }
            // Accent edge.
            color.withAlphaComponent(past ? 0.5 : 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY, width: 2.5, height: rect.height), xRadius: 1.2, yRadius: 1.2).fill()

            // Text, kept on screen while the block scrolls past the left edge.
            var textX = rect.minX + 6
            if textX < 6 { textX = min(6, rect.maxX - 40) }
            let textW = rect.maxX - textX - 4
            guard textW > 18 else { continue }
            let alpha: CGFloat = past ? 0.5 : 1
            let tag = blk.kind.isWork && blk.task != nil ? "\(blk.kind.tag) · \(PlanStyle.length(blk.end - blk.start))"
                : blk.kind == .cls ? "CLASS · \(DayPlanner.hm(blk.start))" : blk.kind.tag
            TBDraw.line(tag, at: NSPoint(x: textX, y: b.midY + 1), width: textW, font: TBDraw.font(7, .heavy),
                        color: NSColor.white.withAlphaComponent(0.72 * alpha))
            TBDraw.line(PlanStyle.title(blk), at: NSPoint(x: textX, y: b.midY - 11), width: textW,
                        font: TBDraw.font(9.5, .semibold), color: NSColor.white.withAlphaComponent(alpha))
        }

        // Due dates: a red flag line with a label.
        for d in plan.blocks where d.kind == .due {
            let dx = x(d.start)
            guard dx > -60, dx < b.maxX + 4 else { continue }
            NSColor.systemRed.setFill()
            NSRect(x: dx - 0.75, y: 0, width: 1.5, height: b.height).fill()
            let label = NSAttributedString(string: "⚑ " + d.title, attributes: [.font: TBDraw.font(7.5, .heavy), .foregroundColor: NSColor.white])
            let w = min(150, label.size().width + 8), hgt: CGFloat = 11
            let lr = NSRect(x: dx + 2, y: b.maxY - hgt - 2, width: w, height: hgt)
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: lr, xRadius: 3, yRadius: 3).fill()
            TBDraw.line("⚑ " + d.title, at: NSPoint(x: lr.minX + 4, y: lr.minY), width: w - 6, font: TBDraw.font(7.5, .heavy), color: .white)
        }

        // Now.
        if isToday, now >= r.start, now <= r.end {
            let nx = x(now)
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = NSColor.systemRed
            glow.shadowBlurRadius = 4
            glow.set()
            NSColor.systemRed.setFill()
            NSRect(x: nx - 0.75, y: 0, width: 1.5, height: b.height).fill()
            NSBezierPath(ovalIn: NSRect(x: nx - 3, y: b.maxY - 6, width: 6, height: 6)).fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        // Soft fade at both edges, so it reads as a strip you can swipe.
        NSGradient(starting: NSColor.black.withAlphaComponent(0.7), ending: .clear)?.draw(in: NSRect(x: 0, y: 0, width: 10, height: b.height), angle: 0)
        NSGradient(starting: .clear, ending: NSColor.black.withAlphaComponent(0.7))?.draw(in: NSRect(x: b.maxX - 10, y: 0, width: 10, height: b.height), angle: 0)
    }
}

/// Two segments on the left of the calendar page: the calendar (events as chips) or Desk's planner.
final class DayModeSwitch: TouchWidget {
    enum Mode: String { case calendar, planner }
    var mode: Mode = .planner { didSet { needsDisplay = true } }
    var onChange: ((Mode) -> Void)?

    override func region(at p: NSPoint) -> Int? { p.x < bounds.midX ? 0 : 1 }

    override func tapped(_ region: Int) {
        let m: Mode = region == 0 ? .calendar : .planner
        guard m != mode else { return }
        mode = m
        onChange?(m)
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds.insetBy(dx: 1, dy: 2)
        NSColor.white.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: b, xRadius: b.height / 2, yRadius: b.height / 2).fill()
        let segments: [(Mode, String, NSColor)] = [
            (.calendar, "calendar", .systemRed),
            (.planner, "calendar.day.timeline.left", .systemPurple),
        ]
        let w = b.width / 2
        for (i, seg) in segments.enumerated() {
            let r = NSRect(x: b.minX + CGFloat(i) * w, y: b.minY, width: w, height: b.height).insetBy(dx: 2, dy: 2)
            let on = seg.0 == mode
            if on || pressed == i {
                (on ? seg.2.withAlphaComponent(0.75) : NSColor.white.withAlphaComponent(0.14)).setFill()
                NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
            }
            TBDraw.draw(TBDraw.symbol(seg.1, 11, on ? .white : NSColor.white.withAlphaComponent(0.5)),
                        centeredAt: NSPoint(x: r.midX, y: r.midY))
        }
    }
}

/// The calendar view: the next two weeks as one strip you swipe, grouped by day. Day headers,
/// event cards (time, title, a bar in the calendar's color, a camera when there's a link),
/// red cards for due dates, the event in progress lit up with how far through it you are.
/// Tap a card to join its call, or open your calendar app.
final class AgendaStripView: NSView {
    var events: [Agenda.Event] = [] {
        didSet {
            guard events != oldValue else { return }
            layoutItems()
            needsDisplay = true
        }
    }
    var onTap: ((Agenda.Event) -> Void)?

    private enum ItemKind { case header(String, Bool), event(Agenda.Event) }
    private struct Item { let kind: ItemKind; let x: CGFloat; let width: CGFloat }
    private var items: [Item] = []
    private var contentWidth: CGFloat = 0
    private var offset: CGFloat = 0
    private var touchStart: (x: CGFloat, offset: CGFloat)?
    private var samples: [(x: CGFloat, t: TimeInterval)] = []
    private var velocity: CGFloat = 0
    private var glide: Timer?
    private var clock: Timer?

    private let titleFont = TBDraw.font(10, .semibold)
    private let timeFont = TBDraw.font(7.5, .heavy)

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        clock?.invalidate()
        clock = nil
        guard window != nil else { glide?.invalidate(); return }
        clock = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }
    }

    func scrollToStart() {
        offset = 0
        needsDisplay = true
    }

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE d"
        return f
    }()

    private static func time(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    private func subtitle(_ e: Agenda.Event) -> String {
        if e.allDay { return "ALL DAY" }
        if e.isDue { return "DUE \(Self.time(e.start))" }
        if e.isNow(Date()) { return "NOW · \(Agenda.duration(e.end.timeIntervalSinceNow)) LEFT" }
        let soon = e.start.timeIntervalSinceNow
        if soon > 0, soon < 3 * 3600 { return "IN \(Agenda.duration(soon).uppercased()) · \(Self.time(e.start))" }
        return "\(Self.time(e.start))–\(Self.time(e.end))"
    }

    private func layoutItems() {
        items = []
        var x: CGFloat = 4
        let cal = Calendar.current
        var lastDay: Date?
        for e in events {
            let day = cal.startOfDay(for: e.start)
            if day != lastDay {
                lastDay = day
                let today = cal.isDateInToday(day)
                let label = today ? "TODAY" : cal.isDateInTomorrow(day) ? "TOMORROW" : Self.dayFormat.string(from: day).uppercased()
                let w = NSAttributedString(string: label, attributes: [.font: timeFont, .kern: 0.8]).size().width + 16
                items.append(Item(kind: .header(label, today), x: x, width: w))
                x += w + 4
            }
            let tw = NSAttributedString(string: e.title, attributes: [.font: titleFont]).size().width
            let sw = NSAttributedString(string: subtitle(e), attributes: [.font: timeFont]).size().width
            let w = min(210, max(70, max(tw, sw) + (e.joinURL != nil ? 30 : 18)))
            items.append(Item(kind: .event(e), x: x, width: w))
            x += w + 5
        }
        contentWidth = x + 4
        offset = max(0, min(offset, maxOffset))
    }

    private var maxOffset: CGFloat { max(0, contentWidth - bounds.width) }

    // MARK: Touch

    override func touchesBegan(with event: NSEvent) {
        guard let t = event.touches(matching: .began, in: self).first else { return }
        glide?.invalidate()
        let x = t.location(in: self).x
        touchStart = (x, offset)
        samples = [(x, ProcessInfo.processInfo.systemUptime)]
    }

    override func touchesMoved(with event: NSEvent) {
        guard let start = touchStart, let t = event.touches(matching: .moved, in: self).first else { return }
        let x = t.location(in: self).x
        offset = max(0, min(maxOffset, start.offset - (x - start.x)))
        samples.append((x, ProcessInfo.processInfo.systemUptime))
        if samples.count > 4 { samples.removeFirst() }
        needsDisplay = true
    }

    override func touchesEnded(with event: NSEvent) {
        defer { touchStart = nil }
        guard let start = touchStart, let t = event.touches(matching: .ended, in: self).first else { return }
        let p = t.location(in: self)
        if abs(p.x - start.x) < 6 {
            let cx = p.x + offset
            if let hit = items.first(where: { cx >= $0.x && cx <= $0.x + $0.width }), case .event(let e) = hit.kind { onTap?(e) }
            return
        }
        if let first = samples.first, let last = samples.last, last.t > first.t {
            velocity = -(last.x - first.x) / CGFloat(last.t - first.t)
            guard abs(velocity) > 60 else { return }
            let g = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] t in
                MainActor.assumeIsolated {
                    guard let self else { t.invalidate(); return }
                    let before = self.offset + self.velocity / 60
                    self.offset = max(0, min(self.maxOffset, before))
                    self.velocity *= 0.93
                    if abs(self.velocity) < 20 || self.offset != before { t.invalidate() }
                    self.needsDisplay = true
                }
            }
            RunLoop.main.add(g, forMode: .common)
            glide = g
        }
    }

    override func touchesCancelled(with event: NSEvent) { touchStart = nil }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        NSColor.white.withAlphaComponent(0.04).setFill()
        b.fill()
        if items.isEmpty {
            TBDraw.line("Nothing in the next two weeks", at: NSPoint(x: 12, y: b.midY - 6), width: b.width - 24,
                        font: TBDraw.font(10.5, .medium), color: NSColor.white.withAlphaComponent(0.55))
            return
        }
        let now = Date()
        for item in items {
            let x0 = item.x - offset
            guard x0 + item.width > -2, x0 < b.maxX + 2 else { continue }
            let r = NSRect(x: x0, y: 2, width: item.width, height: b.height - 4)
            switch item.kind {
            case .header(let label, let today):
                let c: NSColor = today ? TBDraw.green : NSColor.white.withAlphaComponent(0.7)
                (today ? TBDraw.green.withAlphaComponent(0.2) : NSColor.white.withAlphaComponent(0.07)).setFill()
                NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
                let a = NSAttributedString(string: label, attributes: [.font: timeFont, .foregroundColor: c, .kern: 0.8])
                let s = a.size()
                a.draw(at: NSPoint(x: r.midX - s.width / 2, y: r.midY - s.height / 2))
            case .event(let e):
                let color = e.isDue ? NSColor.systemRed : e.color
                let live = e.isNow(now) && !e.allDay
                let past = e.end < now && !e.allDay
                let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
                NSGradient(starting: color.withAlphaComponent(past ? 0.15 : live ? 0.6 : 0.36),
                           ending: color.withAlphaComponent(past ? 0.06 : live ? 0.3 : 0.14))?.draw(in: path, angle: 0)
                if live {
                    let f = CGFloat(now.timeIntervalSince(e.start) / max(60, e.end.timeIntervalSince(e.start)))
                    NSGraphicsContext.saveGraphicsState()
                    path.addClip()
                    NSColor.white.withAlphaComponent(0.14).setFill()
                    NSRect(x: r.minX, y: r.minY, width: r.width * min(1, f), height: r.height).fill()
                    NSGraphicsContext.restoreGraphicsState()
                    NSColor.white.withAlphaComponent(0.85).setStroke()
                    path.lineWidth = 1.2
                    path.stroke()
                }
                color.setFill()
                NSBezierPath(roundedRect: NSRect(x: r.minX, y: r.minY, width: 3, height: r.height), xRadius: 1.5, yRadius: 1.5).fill()
                var textW = r.width - 14
                if e.joinURL != nil {
                    TBDraw.draw(TBDraw.symbol("video.fill", 9, .white), centeredAt: NSPoint(x: r.maxX - 11, y: r.midY))
                    textW -= 14
                }
                TBDraw.line((e.isDue ? "⚑ " : "") + subtitle(e), at: NSPoint(x: r.minX + 8, y: r.midY + 0.5), width: textW,
                            font: timeFont, color: NSColor.white.withAlphaComponent(past ? 0.4 : 0.75))
                TBDraw.line(e.title, at: NSPoint(x: r.minX + 8, y: r.midY - 11), width: textW,
                            font: titleFont, color: NSColor.white.withAlphaComponent(past ? 0.5 : 1))
            }
        }
        NSGradient(starting: .clear, ending: NSColor.black.withAlphaComponent(0.7))?.draw(in: NSRect(x: b.maxX - 10, y: 0, width: 10, height: b.height), angle: 0)
    }
}
