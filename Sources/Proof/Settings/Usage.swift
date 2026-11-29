import Foundation

/// USD per million tokens.
struct ModelPrice {
    let input: Double
    let output: Double
    var cacheWrite: Double { input * 1.25 }   // 5-minute cache writes
    var cacheRead: Double { input * 0.10 }    // cache hits
}

enum Pricing {
    /// Claude list prices for prompts up to 100k tokens (Proof's prompts are far smaller).
    static func anthropic(_ model: String) -> ModelPrice? {
        let m = model.lowercased()
        if m.hasPrefix("claude-haiku-5-5") { return ModelPrice(input: 0.10, output: 0.50) }
        if m.hasPrefix("claude-sonnet-5-5") { return ModelPrice(input: 2, output: 10) }
        if m.hasPrefix("claude-opus-5-5") { return ModelPrice(input: 4, output: 20) }
        if m.hasPrefix("claude-fable-5-2") { return ModelPrice(input: 8, output: 40) }
        return nil
    }

    static func cost(_ r: CheckResult, price: ModelPrice?) -> Double {
        guard let p = price else { return 0 }
        return (Double(r.inputTokens) * p.input
                + Double(r.cacheWriteTokens) * p.cacheWrite
                + Double(r.cacheReadTokens) * p.cacheRead
                + Double(r.outputTokens) * p.output) / 1_000_000
    }

    static func format(_ c: Double) -> String {
        if c == 0 { return "$0" }
        if c < 0.01 { return String(format: "$%.4f", c) }
        return String(format: "$%.2f", c)
    }
}

/// Token and cost totals per day, kept in Proof's preferences. Numbers only, never text.
@MainActor
final class UsageStore: ObservableObject {
    static let shared = UsageStore()

    struct Day: Codable {
        var input = 0
        var cached = 0
        var output = 0
        var checks = 0
        var cost = 0.0
    }

    @Published private(set) var days: [String: Day] = [:]
    @Published private(set) var allTimeCost: Double
    @Published private(set) var lastCheckCost: Double?

    private let d = UserDefaults.standard
    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init() {
        if let data = d.data(forKey: "usage.days"),
           let decoded = try? JSONDecoder().decode([String: Day].self, from: data) {
            days = decoded
        }
        allTimeCost = d.double(forKey: "usage.total")
    }

    func record(_ r: CheckResult, cost: Double) {
        let key = Self.dayFormat.string(from: Date())
        var day = days[key] ?? Day()
        day.input += r.inputTokens + r.cacheReadTokens + r.cacheWriteTokens
        day.cached += r.cacheReadTokens
        day.output += r.outputTokens
        day.checks += 1
        day.cost += cost
        days[key] = day
        allTimeCost += cost
        lastCheckCost = cost
        if days.count > 400 {
            for k in days.keys.sorted().prefix(days.count - 400) { days[k] = nil }
        }
        save()
    }

    var today: Day { days[Self.dayFormat.string(from: Date())] ?? Day() }

    var thisMonth: Day {
        let prefix = String(Self.dayFormat.string(from: Date()).prefix(7))
        return days.filter { $0.key.hasPrefix(prefix) }.values.reduce(into: Day()) { sum, day in
            sum.input += day.input
            sum.cached += day.cached
            sum.output += day.output
            sum.checks += day.checks
            sum.cost += day.cost
        }
    }

    /// "Last check $0.0001 · Total $0.52"
    var shortLine: String {
        let last = lastCheckCost.map { Pricing.format($0) } ?? "-"
        return "Last check \(last) · Total \(Pricing.format(allTimeCost))"
    }

    func resetAll() {
        days = [:]
        allTimeCost = 0
        lastCheckCost = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(days) { d.set(data, forKey: "usage.days") }
        d.set(allTimeCost, forKey: "usage.total")
    }
}
