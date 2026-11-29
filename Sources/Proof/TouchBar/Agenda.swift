import AppKit
import EventKit

/// Today's and tomorrow's events for the Touch Bar, from the same sources as Desk's cards:
/// the macOS calendars Desk shows (your Google calendars, not the old IB one) plus Desk's
/// Blackboard feed (classes and due dates). Without Desk, Proof picks Google calendars itself.
@MainActor
final class Agenda: ObservableObject {
    static let shared = Agenda()

    struct CalendarInfo: Identifiable {
        let id: String
        let title: String
        let source: String
        let color: NSColor
        let on: Bool
    }
    struct Event: Identifiable, Equatable {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let color: NSColor
        let joinURL: URL?
        /// A deadline (Blackboard writes due dates as zero-length events).
        var isDue = false
        var location: String? = nil
        var allDay = false

        func isNow(_ now: Date) -> Bool { start <= now && now < end }

        /// In person unless the location is empty or says online / zoom / teams (same rule as Desk).
        var inPerson: Bool {
            guard let loc = location?.trimmingCharacters(in: .whitespaces), !loc.isEmpty else { return false }
            return loc.range(of: #"^(online|virtual|zoom|remote|teams|meet)"#, options: [.regularExpression, .caseInsensitive]) == nil
        }
    }

    enum Access { case unknown, granted, denied }

    @Published private(set) var events: [Event] = []
    /// Use the calendars you picked in Desk (default on when Desk is installed).
    @Published var followDesk: Bool {
        didSet { UserDefaults.standard.set(followDesk, forKey: "tb.calFollowDesk"); reload() }
    }
    @Published private(set) var deskFeedCount = 0
    @Published private(set) var access: Access = .unknown

    private let store = EKEventStore()
    private var observer: NSObjectProtocol?
    private var timer: Timer?
    private var started = false

    init() {
        followDesk = UserDefaults.standard.object(forKey: "tb.calFollowDesk") as? Bool ?? true
    }

    // MARK: Desk's choices

    private static let deskDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Desk", isDirectory: true)

    /// Desk's ticked macOS calendars, read from its preferences (nil if Desk never ran).
    private var deskShown: Set<String>? {
        guard let ids = UserDefaults(suiteName: "app.desk.local")?.stringArray(forKey: "shownCalendarsV2") else { return nil }
        return Set(ids)
    }

    var hasDesk: Bool { deskShown != nil || FileManager.default.fileExists(atPath: Self.deskDir.appendingPathComponent("feeds.json").path) }

    private struct DeskFeed: Decodable { let id: String; let name: String; let enabled: Bool? }
    private struct DeskFeedItem: Decodable {
        let uid: String
        let title: String
        let start: Date
        let end: Date
        let allDay: Bool
        let location: String?
        let feedID: String
    }

    private func loadDesk<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: Self.deskDir.appendingPathComponent(name)) else { return nil }
        return try? d.decode(type, from: data)
    }

    /// Blackboard (and any other feed you added to Desk), from the copy Desk refreshes every 30 minutes.
    /// IDs match Desk's, so deadlines you ticked off in Desk's planner stay ticked here.
    private func deskFeedEvents(from: Date, to: Date) -> [Event] {
        guard followDesk, let feeds = loadDesk([DeskFeed].self, "feeds.json"),
              let items = loadDesk([DeskFeedItem].self, "feed-cache.json") else { return [] }
        let on = Set(feeds.filter { $0.enabled ?? true }.map(\.id))
        deskFeedCount = feeds.filter { $0.enabled ?? true }.count
        let purple = NSColor(calibratedRed: 0.66, green: 0.56, blue: 1.0, alpha: 1)
        return items
            .filter { on.contains($0.feedID) && $0.start < to && $0.end >= from }
            .map { f in
                let due = !f.allDay && f.end.timeIntervalSince(f.start) < 60
                return Event(id: "feed-" + f.uid, title: Self.shortTitle(f.title),
                             start: f.start, end: due ? f.start.addingTimeInterval(60) : f.end, color: purple,
                             joinURL: f.location.flatMap(Self.link), isDue: due,
                             location: (f.location?.isEmpty == false) ? f.location : nil, allDay: f.allDay)
            }
    }

    /// Everything from your sources between two dates: Desk's feeds plus the ticked calendars.
    /// The same class coming from both Blackboard and Google shows once.
    func collect(from: Date, to: Date) -> [Event] {
        var all = deskFeedEvents(from: from, to: to)
        if access == .granted {
            let calendars = store.calendars(for: .event).filter(isOn)
            if !calendars.isEmpty {
                let predicate = store.predicateForEvents(withStart: from, end: to, calendars: calendars)
                all += store.events(matching: predicate)
                    .filter { $0.status != .canceled && !Self.declined($0) }
                    .map { e in
                        let due = !e.isAllDay && e.endDate.timeIntervalSince(e.startDate) < 60
                        let loc = e.location?.trimmingCharacters(in: .whitespaces)
                        return Event(id: (e.eventIdentifier ?? UUID().uuidString) + "\(e.startDate.timeIntervalSince1970)",
                                     title: Self.shortTitle(e.title ?? ""),
                                     start: e.startDate, end: due ? e.startDate.addingTimeInterval(60) : e.endDate,
                                     color: e.calendar?.color ?? .systemRed,
                                     joinURL: Self.joinURL(e), isDue: due,
                                     location: (loc?.isEmpty == false) ? loc : nil, allDay: e.isAllDay)
                    }
            }
        }
        var seen = Set<String>()
        return all.sorted { $0.start < $1.start }
            .filter { seen.insert("\($0.title.lowercased())|\(Int($0.start.timeIntervalSince1970 / 60))").inserted }
    }

    /// Everything still to come in the next `days` days (and what's on now), for the calendar view.
    func upcoming(days: Int) -> [Event] {
        let now = Date()
        let start = Calendar.current.startOfDay(for: now)
        return collect(from: start, to: start.addingTimeInterval(Double(days) * 86_400))
            .filter { $0.allDay ? $0.end > start : $0.end > now }
    }

    /// A whole day, for the planner.
    func events(on day: Date) -> [Event] {
        let start = Calendar.current.startOfDay(for: day)
        return collect(from: start, to: start.addingTimeInterval(86_400))
            .filter { !$0.allDay || Calendar.current.isDate($0.start, inSameDayAs: day) }
    }

    /// Due dates from `day` through the next `days` days.
    func deadlines(within days: Int, from day: Date) -> [Event] {
        let start = Calendar.current.startOfDay(for: day)
        return collect(from: start, to: start.addingTimeInterval(Double(days) * 86_400)).filter(\.isDue)
    }

    /// "Advanced Corporate Finance S12" → "Advanced Corporate Finance"; long "Course: topic" titles keep the course.
    static func shortTitle(_ s: String) -> String {
        var t = s
        if let r = t.range(of: #"\s+S\d+$"#, options: .regularExpression) { t.removeSubrange(r) }
        if t.count > 30, let colon = t.firstIndex(of: ":") { t = String(t[..<colon]) }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Untitled" : t
    }

    /// The same rule Desk uses: Google accounts and Blackboard on; IB, holidays, birthdays and Siri off.
    nonisolated static func shownByDefault(title: String, account: String) -> Bool {
        let t = title.lowercased(), a = account.lowercased()
        if t.contains("blackboard") { return true }
        if title.range(of: #"\bIB\b"#, options: .regularExpression) != nil { return false }
        for w in ["festiv", "holiday", "birthday", "compleann", "siri", "reminder", "week number"] where t.contains(w) { return false }
        return a.contains("gmail") || a.contains("google") || t.contains("@gmail.com") || t.contains("google")
    }

    /// Your on/off choice per calendar (Settings → Touch Bar → Calendars), by calendar ID.
    private var choices: [String: Bool] {
        get { UserDefaults.standard.dictionary(forKey: "tb.calendars") as? [String: Bool] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "tb.calendars") }
    }

    /// Following Desk: exactly the calendars ticked there. Otherwise your choice here, and until
    /// you choose, Desk's rule (Google on, IB and holidays off).
    private func isOn(_ c: EKCalendar) -> Bool {
        if followDesk, let desk = deskShown { return desk.contains(c.calendarIdentifier) }
        if let choice = choices[c.calendarIdentifier] { return choice }
        return Self.shownByDefault(title: c.title, account: c.source?.title ?? "")
    }

    var calendars: [CalendarInfo] {
        guard access == .granted else { return [] }
        return store.calendars(for: .event)
            .map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title, source: $0.source?.title ?? "",
                                color: $0.color ?? .systemRed, on: isOn($0)) }
            .sorted { ($0.source, $0.title) < ($1.source, $1.title) }
    }

    func setCalendar(_ id: String, on: Bool) {
        var c = choices
        c[id] = on
        choices = c
        reload()
    }

    private static let linkPattern = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"]*(zoom\.us/(j|my|w)/|meet\.google\.com/|teams\.microsoft\.com/l/meetup|teams\.live\.com/meet|facetime\.apple\.com/join)[^\s<>"]*"#,
        options: .caseInsensitive)

    func start() {
        guard !started else { return }
        started = true
        refreshAccess()
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        reload()
    }

    private func refreshAccess() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: access = .granted
        case .notDetermined: access = .unknown
        default: access = .denied
        }
    }

    /// Asks macOS for Calendar access; if you said no before, opens the settings page.
    func connect() {
        if access == .denied {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        store.requestFullAccessToEvents { [weak self] _, _ in
            Task { @MainActor in
                self?.refreshAccess()
                self?.reload()
            }
        }
    }

    func reload() {
        refreshAccess()
        let now = Date()
        let cal = Calendar.current
        let end = cal.date(byAdding: .day, value: 2, to: cal.startOfDay(for: now)) ?? now.addingTimeInterval(172_800)
        events = collect(from: now.addingTimeInterval(-6 * 3600), to: end)
            .filter { !$0.allDay && $0.end > now }
            .prefix(14)
            .map { $0 }
    }

    private static func declined(_ e: EKEvent) -> Bool {
        e.attendees?.first(where: { $0.isCurrentUser })?.participantStatus == .declined
    }

    private static func link(_ text: String) -> URL? {
        let ns = text as NSString
        guard let m = linkPattern.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return URL(string: ns.substring(with: m.range))
    }

    /// The event in progress, or the next one.
    func next(_ now: Date = Date()) -> Event? {
        events.first { $0.isNow(now) } ?? events.first { $0.start > now }
    }

    private static func joinURL(_ e: EKEvent) -> URL? {
        if let u = e.url, linkPattern.firstMatch(in: u.absoluteString, range: NSRange(location: 0, length: (u.absoluteString as NSString).length)) != nil {
            return u
        }
        for field in [e.location, e.notes].compactMap({ $0 }) {
            let ns = field as NSString
            if let m = linkPattern.firstMatch(in: field, range: NSRange(location: 0, length: ns.length)) {
                return URL(string: ns.substring(with: m.range))
            }
        }
        return nil
    }

    static func countdown(_ e: Event, _ now: Date = Date()) -> String {
        if e.isNow(now) { return "now · \(duration(e.end.timeIntervalSince(now))) left" }
        return "in " + duration(e.start.timeIntervalSince(now))
    }

    /// For a chip: "Standup · in 12m" when it's close, "Tue 09:00 Standup" when it's hours away.
    static func label(_ e: Event, _ now: Date = Date()) -> String {
        if e.isDue {
            return e.start.timeIntervalSince(now) < 24 * 3600 ? "Due · \(e.title) · \(countdown(e, now))" : "Due \(time(e.start)) · \(e.title)"
        }
        return e.isNow(now) || e.start.timeIntervalSince(now) < 4 * 3600
            ? "\(e.title) · \(countdown(e, now))"
            : "\(time(e.start)) \(e.title)"
    }

    static func duration(_ s: TimeInterval) -> String {
        let m = Int((s / 60).rounded(.up))
        if m < 60 { return "\(m)m" }
        let h = m / 60, r = m % 60
        return r == 0 ? "\(h)h" : "\(h)h \(r)m"
    }

    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : Calendar.current.isDateInTomorrow(d) ? "'Tomorrow' HH:mm" : "EEE HH:mm"
        return f.string(from: d)
    }

    /// Notion Calendar if installed, otherwise Apple Calendar.
    static func openCalendarApp() {
        for id in ["com.cron.electron", "com.apple.iCal"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
    }
}
