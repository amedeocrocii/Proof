import Foundation

/// One button on the Touch Bar (and in the menu bar's Rewrite submenu).
struct TouchBarAction: Codable, Identifiable, Equatable {
    enum Output: String, Codable, CaseIterable, Identifiable {
        case replace    // rewrites the text in place
        case answer     // shows the result in a floating card, text untouched
        var id: String { rawValue }
        var label: String { self == .replace ? "Replace the text" : "Show an answer" }
    }

    var id: String
    var title: String
    var symbol: String          // SF Symbol name; empty = text only
    var instruction: String
    var output: Output
    var enabled = true
    /// Also offered when you're not in a text field (selected text on a web page, PDF…).
    /// Replace actions run as answers there, since there's nothing to write into.
    var whileReading = false
    var builtIn = false
}

extension TouchBarAction {
    static let defaults: [TouchBarAction] = [
        .init(id: "fix", title: "Fix", symbol: "wand.and.stars",
              instruction: "Correct spelling, grammar, punctuation and missing accents. Change nothing else: same words, same tone, same structure.",
              output: .replace, builtIn: true),
        .init(id: "shorter", title: "Shorter", symbol: "arrow.down.right.and.arrow.up.left",
              instruction: "Make it about a third shorter. Keep every fact, name, number and request. Cut filler first.",
              output: .replace, builtIn: true),
        .init(id: "clearer", title: "Clearer", symbol: "sparkles",
              instruction: "Rewrite so it reads clearly and flows well. Same meaning, same length or shorter. Put the main point or the ask first if it is buried.",
              output: .replace, builtIn: true),
        .init(id: "formal", title: "Formal", symbol: "briefcase",
              instruction: "Rewrite in a professional register for a recruiter, professor or client. Polished but understated, never stiff or flowery.",
              output: .replace, builtIn: true),
        .init(id: "casual", title: "Casual", symbol: "bubble.left",
              instruction: "Rewrite in a relaxed, friendly register, like a message to a friend or a colleague you know well.",
              output: .replace, builtIn: true),
        .init(id: "en", title: "English", symbol: "globe.europe.africa",
              instruction: "Translate into natural, idiomatic English. If it is already English, return it polished into natural English.",
              output: .replace, whileReading: true, builtIn: true),
        .init(id: "it", title: "Italiano", symbol: "globe.europe.africa.fill",
              instruction: "Translate into natural, idiomatic Italian. If it is already Italian, return it polished into natural Italian.",
              output: .replace, whileReading: true, builtIn: true),
        .init(id: "bullets", title: "Bullets", symbol: "list.bullet",
              instruction: "Turn it into a short bulleted list, one idea per line, each line starting with \"- \". Keep all information.",
              output: .replace, builtIn: true),
        .init(id: "reply", title: "Reply", symbol: "arrowshape.turn.up.left",
              instruction: "This is a message the user received. Write the reply the user would most likely send: same language as the message, direct, warm but understated, as short as it can be. Return only the reply.",
              output: .answer, whileReading: true, builtIn: true),
        .init(id: "explain", title: "Explain", symbol: "lightbulb",
              instruction: "Explain this simply and briefly. If it contains jargon, a formula, code or an error message, say what it means and why it matters. 3 to 6 sentences.",
              output: .answer, whileReading: true, builtIn: true),
        .init(id: "summary", title: "Summary", symbol: "text.append",
              instruction: "Summarize in 3 to 5 bullet points starting with \"- \". Keep the key numbers, names and dates.",
              output: .answer, whileReading: true, builtIn: true),
    ]
}

/// A button you added for one app in Settings → Touch Bar: a name, an icon and a shortcut.
struct CustomAppButton: Codable, Identifiable, Equatable {
    var id = UUID()
    var bundleID: String
    var title: String
    var symbol: String
    var shortcut: Shortcut
}

/// The user's actions and Touch Bar options, in Proof's preferences.
@MainActor
final class TouchBarStore: ObservableObject {
    static let shared = TouchBarStore()

    private let d = UserDefaults.standard

    @Published var actions: [TouchBarAction] { didSet { saveActions() } }
    @Published var enabled: Bool { didSet { d.set(enabled, forKey: "tb.enabled") } }
    /// Off (default): the bar stays the system-style one and the AI buttons open with ✦.
    /// On: they slide in by themselves while you type in a text field.
    @Published var autoOpenWhileTyping: Bool { didSet { d.set(autoOpenWhileTyping, forKey: "tb.autoOpen") } }
    @Published var showAppControls: Bool { didSet { d.set(showAppControls, forKey: "tb.appControls") } }
    @Published var showNowPlaying: Bool { didSet { d.set(showNowPlaying, forKey: "tb.nowPlaying") } }
    @Published var showStats: Bool { didSet { d.set(showStats, forKey: "tb.stats") } }
    /// Tap fn to switch between Apple's Touch Bar and Proof's.
    @Published var fnToggle: Bool { didSet { d.set(fnToggle, forKey: "tb.fnToggle") } }
    /// On (default): the normal bar is Apple's real one; macOS slides between them.
    /// Off: the normal bar is Proof's copy of Apple's, so fn switches instantly.
    @Published var realAppleBar: Bool { didSet { d.set(realAppleBar, forKey: "tb.realApple2") } }
    /// Call buttons come up by themselves when a Zoom, Meet or Teams call starts.
    @Published var autoCallPage: Bool { didSet { d.set(autoCallPage, forKey: "tb.autoCall") } }
    @Published var showClipboard: Bool { didSet { d.set(showClipboard, forKey: "tb.clipboard") } }
    @Published var showCalendar: Bool { didSet { d.set(showCalendar, forKey: "tb.calendar") } }
    @Published var customButtons: [CustomAppButton] {
        didSet { if let data = try? JSONEncoder().encode(customButtons) { d.set(data, forKey: "tb.customButtons") } }
    }
    /// Apps whose built-in buttons you switched off (only your own buttons show).
    @Published var hiddenBuiltIns: Set<String> { didSet { d.set(Array(hiddenBuiltIns).sorted(), forKey: "tb.hiddenBuiltIns") } }
    @Published var showSuggestions: Bool { didSet { d.set(showSuggestions, forKey: "tb.showSuggestions") } }
    /// Optional stronger model for Touch Bar actions (Anthropic only). Empty = same as checking.
    @Published var anthropicModelOverride: String { didSet { d.set(anthropicModelOverride, forKey: "tb.model") } }

    init() {
        enabled = d.object(forKey: "tb.enabled") as? Bool ?? true
        autoOpenWhileTyping = d.object(forKey: "tb.autoOpen") as? Bool ?? false
        showAppControls = d.object(forKey: "tb.appControls") as? Bool ?? true
        showNowPlaying = d.object(forKey: "tb.nowPlaying") as? Bool ?? true
        showStats = d.object(forKey: "tb.stats") as? Bool ?? true
        fnToggle = d.object(forKey: "tb.fnToggle") as? Bool ?? true
        realAppleBar = d.object(forKey: "tb.realApple2") as? Bool ?? true
        autoCallPage = d.object(forKey: "tb.autoCall") as? Bool ?? true
        showClipboard = d.object(forKey: "tb.clipboard") as? Bool ?? true
        showCalendar = d.object(forKey: "tb.calendar") as? Bool ?? true
        customButtons = (d.data(forKey: "tb.customButtons")).flatMap { try? JSONDecoder().decode([CustomAppButton].self, from: $0) } ?? []
        hiddenBuiltIns = Set(d.stringArray(forKey: "tb.hiddenBuiltIns") ?? [])
        showSuggestions = d.object(forKey: "tb.showSuggestions") as? Bool ?? true
        anthropicModelOverride = d.string(forKey: "tb.model") ?? ""

        var loaded: [TouchBarAction] = []
        if let data = d.data(forKey: "tb.actions"),
           let decoded = try? JSONDecoder().decode([TouchBarAction].self, from: data) {
            loaded = decoded
        }
        if loaded.isEmpty {
            loaded = TouchBarAction.defaults
        } else {
            // Built-ins added in a later version show up without wiping your edits.
            for def in TouchBarAction.defaults where !loaded.contains(where: { $0.id == def.id }) {
                loaded.append(def)
            }
        }
        actions = loaded
    }

    var writeActions: [TouchBarAction] { actions.filter(\.enabled) }
    var readActions: [TouchBarAction] { actions.filter { $0.enabled && $0.whileReading } }

    func action(_ id: String) -> TouchBarAction? { actions.first { $0.id == id } }

    func addCustom() {
        actions.append(TouchBarAction(id: "custom-" + UUID().uuidString.prefix(8).lowercased(),
                                      title: "New", symbol: "star",
                                      instruction: "Describe what this button should do with the text.",
                                      output: .replace))
    }

    func remove(_ id: String) { actions.removeAll { $0.id == id && !$0.builtIn } }

    func move(_ id: String, by offset: Int) {
        guard let i = actions.firstIndex(where: { $0.id == id }) else { return }
        let j = i + offset
        guard actions.indices.contains(j) else { return }
        actions.swapAt(i, j)
    }

    func restoreBuiltIn(_ id: String) {
        guard let def = TouchBarAction.defaults.first(where: { $0.id == id }),
              let i = actions.firstIndex(where: { $0.id == id }) else { return }
        actions[i] = def
    }

    func resetAll() { actions = TouchBarAction.defaults }

    private func saveActions() {
        if let data = try? JSONEncoder().encode(actions) { d.set(data, forKey: "tb.actions") }
    }
}
