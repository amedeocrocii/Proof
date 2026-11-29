import AppKit

/// Desk's planner, on the Touch Bar. Same engine as Desk's Planner card (a port of the Morning
/// Dashboard): your classes from Google + Blackboard, commute around in-person days, lunch in a
/// midday gap, the best gap near your focus peak as deep work, the rest as practice or admin with
/// breaks. Work blocks are filled with your Desk to-dos and Blackboard deadlines, in the same
/// order Desk uses, honouring what you marked done, dropped or moved in Desk.
@MainActor
final class DayPlanner {
    struct Settings: Codable, Equatable {
        var dayStart: Double = 8
        var dayEnd: Double = 23
        var minBlock: Double = 45
        var buffer: Double = 15
        var peak: Double = 75
        var intensity: Double = 50
        var commute: Double = 30
        var lunch: Double = 45
    }

    struct PlanTask: Equatable {
        let id: String
        let title: String
        let due: Date?
    }

    struct Block: Identifiable, Equatable {
        enum Kind: String {
            case cls, commute, lunch, due, prep, rest, deep, practice, admin

            var tag: String {
                switch self {
                case .cls: return "CLASS"
                case .commute: return "COMMUTE"
                case .lunch: return "LUNCH"
                case .due: return "DUE"
                case .prep: return "PREP"
                case .rest: return "BREAK"
                case .deep: return "DEEP WORK"
                case .practice: return "PRACTICE"
                case .admin: return "ADMIN"
                }
            }

            var isWork: Bool { self == .deep || self == .practice || self == .admin }
        }

        let kind: Kind
        let start: Int        // minutes from midnight
        let end: Int
        let title: String
        let detail: String
        var event: Agenda.Event? = nil
        var task: PlanTask? = nil

        var id: String { "\(kind.rawValue)-\(start)-\(end)-\(title)" }
    }

    struct Plan: Equatable {
        var day: Date
        var blocks: [Block]
        var freeMinutes: Int
        var classCount: Int
        var dueCount: Int
        var assigned: Int
        var settings: Settings
    }

    private let agenda: Agenda
    init(agenda: Agenda) { self.agenda = agenda }

    // MARK: Desk's files (read only; Desk owns them)

    private struct State: Decodable {
        var doneDeadlines: Set<String>?
        var dropped: [String: Set<String>]?
        var deferred: [String: String]?
        var later: [String: [String]]?
    }

    private struct Todo: Decodable {
        let id: UUID
        let text: String
        let done: Bool?
        let due: Date?
    }

    private static let deskDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Desk", isDirectory: true)

    private func load<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: Self.deskDir.appendingPathComponent(name)) else { return nil }
        return try? d.decode(type, from: data)
    }

    static func key(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func minutes(_ d: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    static func hm(_ m: Int) -> String { String(format: "%02d:%02d", m / 60 % 24, m % 60) }

    // MARK: Plan

    func plan(for day: Date, now: Date = Date()) -> Plan {
        let settings = load(Settings.self, "planner-settings.json") ?? Settings()
        let events = agenda.events(on: day)
        let built = Self.build(day: day, events: events, s: settings)
        var blocks = built.blocks
        let isToday = Calendar.current.isDate(day, inSameDayAs: now)
        let nowMin = Self.minutes(now)

        // Deep work gets the top task, then practice, then admin, each in time order (as in Desk).
        var pool = tasks(for: day)
        let open = blocks.indices.filter { blocks[$0].kind.isWork && (!isToday || blocks[$0].end > nowMin) }
        let rank: (Block.Kind) -> Int = { $0 == .deep ? 0 : ($0 == .practice ? 1 : 2) }
        let order = open.sorted { a, b in
            let ra = rank(blocks[a].kind), rb = rank(blocks[b].kind)
            return ra != rb ? ra < rb : blocks[a].start < blocks[b].start
        }
        var assigned = 0
        for i in order where !pool.isEmpty {
            blocks[i].task = pool.removeFirst()
            assigned += 1
        }
        return Plan(day: day, blocks: blocks, freeMinutes: built.free,
                    classCount: blocks.filter { $0.kind == .cls }.count,
                    dueCount: blocks.filter { $0.kind == .due }.count,
                    assigned: assigned, settings: settings)
    }

    /// Open Desk to-dos + deadlines in the next 10 days, minus what you dropped, deferred or finished.
    private func tasks(for day: Date) -> [PlanTask] {
        let k = Self.key(day)
        let state = load(State.self, "planner.json")
        let dropped = state?.dropped?[k] ?? []
        let deferred = state?.deferred ?? [:]
        let done = state?.doneDeadlines ?? []
        var list: [PlanTask] = []
        for t in load([Todo].self, "todos.json") ?? [] where t.done != true {
            let id = "todo-" + t.id.uuidString
            if dropped.contains(id) { continue }
            if let first = deferred[id], first > k { continue }
            list.append(PlanTask(id: id, title: t.text, due: t.due))
        }
        for d in agenda.deadlines(within: 10, from: day) {
            let id = "due-" + d.id
            if done.contains(id) || dropped.contains(id) { continue }
            if let first = deferred[id], first > k { continue }
            list.append(PlanTask(id: id, title: d.title, due: d.start))
        }
        let later = state?.later?[k] ?? []
        return list.sorted { a, b in
            let la = later.firstIndex(of: a.id), lb = later.firstIndex(of: b.id)
            if (la == nil) != (lb == nil) { return la == nil }
            if let la, let lb, la != lb { return la < lb }
            switch (a.due, b.due) {
            case let (x?, y?): return x < y
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return a.title < b.title
            }
        }
    }

    // MARK: Engine (same rules as Desk's PlannerEngine)

    private static let campus = "64 Wooster St"

    private static func merge(_ iv: [(Int, Int)]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        for x in iv.sorted(by: { $0.0 < $1.0 }) {
            if let last = out.last, x.0 <= last.1 {
                out[out.count - 1].1 = max(last.1, x.1)
            } else {
                out.append(x)
            }
        }
        return out
    }

    static func build(day: Date, events: [Agenda.Event], s: Settings) -> (blocks: [Block], free: Int) {
        let cal = Calendar.current
        let classes: [(ev: Agenda.Event, s: Int, e: Int)] = events
            .filter { !$0.allDay && !$0.isDue }
            .map { ev -> (ev: Agenda.Event, s: Int, e: Int) in
                let st = cal.isDate(ev.start, inSameDayAs: day) ? minutes(ev.start) : 0
                let en = cal.isDate(ev.end, inSameDayAs: day) ? minutes(ev.end) : 24 * 60 - 1
                return (ev: ev, s: st, e: max(st, en))
            }
            .sorted { $0.s < $1.s }
        let dues = events.filter { $0.isDue && cal.isDate($0.start, inSameDayAs: day) }

        var blocks: [Block] = []
        for c in classes {
            let detail = [c.ev.location, c.ev.inPerson ? "in person" : nil].compactMap { $0 }.joined(separator: " · ")
            blocks.append(Block(kind: .cls, start: c.s, end: c.e, title: c.ev.title, detail: detail, event: c.ev))
        }
        for d in dues {
            let st = minutes(d.start)
            blocks.append(Block(kind: .due, start: st, end: st, title: d.title, detail: "Due \(hm(st))", event: d))
        }

        let w0 = Int(s.dayStart * 60)
        let w1 = min(24 * 60 - 1, Int(s.dayEnd * 60))
        guard w1 > w0 else { return (blocks.sorted { $0.start < $1.start }, 0) }
        let minB = max(10, Int(s.minBlock))
        let buf = Int(s.buffer)
        let com = Int(s.commute)

        // Commute: one trip out before the first in-person class, one back after the last.
        let campusClasses = classes.filter { $0.ev.inPerson }
        var commutes: [Block] = []
        if com > 0, let first = campusClasses.min(by: { $0.s < $1.s }), let last = campusClasses.max(by: { $0.e < $1.e }) {
            commutes.append(Block(kind: .commute, start: max(0, first.s - com), end: first.s,
                                  title: "Travel to campus", detail: "Home → \(campus) · \(com) min"))
            commutes.append(Block(kind: .commute, start: last.e, end: min(24 * 60 - 1, last.e + com),
                                  title: "Travel home", detail: "\(campus) → Home · \(com) min"))
        }
        blocks += commutes

        var reserved: [(Int, Int)] = classes.map { (max(w0, $0.s - buf), min(w1, $0.e + buf)) }
        reserved += commutes.map { (max(w0, $0.start), min(w1, $0.end)) }
        let busy = merge(reserved.filter { $0.1 > $0.0 })
        var gaps: [(Int, Int)] = []
        var cursor = w0
        for b in busy {
            if b.0 - cursor >= minB { gaps.append((cursor, b.0)) }
            cursor = max(cursor, b.1)
        }
        if w1 - cursor >= minB { gaps.append((cursor, w1)) }

        // Lunch, as close to 12:30 as a gap allows.
        let lun = Int(s.lunch)
        if lun > 0 {
            let lo = 11 * 60, hi = 15 * 60, target = 12 * 60 + 30
            var best: (idx: Int, start: Int, score: Int)?
            for (i, g) in gaps.enumerated() {
                let from = max(g.0, lo), to = min(g.1, hi)
                guard to - from >= lun else { continue }
                let start = min(max(target, from), to - lun)
                let score = abs(start - target)
                if best == nil || score < best!.score { best = (i, start, score) }
            }
            if let b = best {
                let lunch = Block(kind: .lunch, start: b.start, end: b.start + lun, title: "Lunch",
                                  detail: campusClasses.isEmpty ? "Step away from the desk" : "Break near campus")
                blocks.append(lunch)
                let g = gaps[b.idx]
                let parts = [(g.0, lunch.start), (lunch.end, g.1)].filter { $0.1 - $0.0 >= minB }
                gaps.remove(at: b.idx)
                gaps.insert(contentsOf: parts, at: b.idx)
            }
        }

        // Deep-work gap: long and close to your focus peak.
        let peakMin = (9 + (100 - s.peak) / 100 * 8) * 60
        var bestGap: Int?
        var bestScore = -Double.infinity
        for (i, g) in gaps.enumerated() {
            let len = Double(g.1 - g.0)
            let mid = Double(g.0 + g.1) / 2
            let score = len - abs(mid - peakMin) * 0.55
            if score > bestScore { bestScore = score; bestGap = i }
        }
        let chunk = s.intensity >= 67 ? 150 : (s.intensity >= 34 ? 120 : 90)
        let breakLen = s.intensity >= 67 ? 15 : (s.intensity >= 34 ? 20 : 25)
        let deepText = s.intensity >= 67 ? "Hardest task of the day. Phone away."
            : (s.intensity < 34 ? "One meaningful task, no multitasking." : "Your best thinking window.")

        for (i, g) in gaps.enumerated() {
            let a = g.0, b = g.1, len = b - a
            let nextClass = classes.first(where: { $0.s >= b - 1 && $0.s - b <= 90 })
            let prevClass = classes.last(where: { $0.e <= a + 1 })
            if let nc = nextClass, len <= 90 {
                blocks.append(Block(kind: .prep, start: a, end: b, title: "Prep: \(nc.ev.title)",
                                    detail: "Skim notes, set up, get to \(nc.ev.location ?? "class")"))
                continue
            }
            if let pc = prevClass, pc.e - pc.s >= 150, len <= 75 {
                blocks.append(Block(kind: .rest, start: a, end: b, title: "Reset", detail: "Eat, walk, decompress after a long session"))
                continue
            }
            var c = a
            var n = 0
            while b - c >= minB {
                let take = min(chunk, b - c)
                let kind: Block.Kind
                let title: String
                let detail: String
                if i == bestGap && n == 0 {
                    kind = .deep; title = "Deep work"; detail = deepText
                } else if take >= 90 {
                    kind = .practice; title = "Practice / review"; detail = "Exercises, redo problems from the last session"
                } else {
                    kind = .admin; title = "Admin & inbox"; detail = "Email, career portal, forms, errands"
                }
                blocks.append(Block(kind: kind, start: c, end: c + take, title: title, detail: detail))
                c += take
                if b - c >= minB + breakLen {
                    blocks.append(Block(kind: .rest, start: c, end: c + breakLen, title: "Break", detail: "Stand up, move, eyes off the screen"))
                    c += breakLen
                } else {
                    break
                }
                n += 1
                if n > 6 { break }
            }
        }

        let free = gaps.reduce(0) { $0 + ($1.1 - $1.0) }
        return (blocks.sorted { $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end }, free)
    }
}
