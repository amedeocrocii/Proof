import Carbon
import Foundation

/// Settings for Look (ask about anything on screen).
@MainActor
final class LookSettings: ObservableObject {
    static let shared = LookSettings()
    static let defaultModel = "claude-sonnet-5-5"
    static let defaultShortcut = Shortcut(keyCode: UInt32(kVK_ANSI_L), modifiers: UInt32(controlKey | optionKey))

    private let d = UserDefaults.standard

    /// Anthropic model for screenshots. Reading charts and dense tables is where a stronger model
    /// earns its price: about half a cent a look with Sonnet. Empty = the checking model.
    @Published var model: String { didSet { d.set(model, forKey: "look.model") } }
    @Published var shortcut: Shortcut {
        didSet { if let data = try? JSONEncoder().encode(shortcut) { d.set(data, forKey: "look.shortcut") } }
    }
    /// The question asked as soon as you finish the box.
    @Published var firstQuestion: LookQuestion { didSet { d.set(firstQuestion.rawValue, forKey: "look.first") } }

    init() {
        model = d.string(forKey: "look.model") ?? Self.defaultModel
        shortcut = d.data(forKey: "look.shortcut").flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? Self.defaultShortcut
        firstQuestion = LookQuestion(rawValue: d.string(forKey: "look.first") ?? "") ?? .explain
    }

    func resolvedModel(fallback: String) -> String {
        let m = model.trimmingCharacters(in: .whitespaces)
        return m.isEmpty ? fallback : m
    }
}

/// The one-tap questions under every answer.
enum LookQuestion: String, CaseIterable, Identifiable {
    case explain, summary, numbers, chart, check, reply, translate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .explain: return "Explain"
        case .summary: return "Summary"
        case .numbers: return "Key numbers"
        case .chart: return "Read the chart"
        case .check: return "Find mistakes"
        case .reply: return "Draft a reply"
        case .translate: return "Translate"
        }
    }

    var symbol: String {
        switch self {
        case .explain: return "lightbulb"
        case .summary: return "list.bullet"
        case .numbers: return "number"
        case .chart: return "chart.xyaxis.line"
        case .check: return "checkmark.shield"
        case .reply: return "arrowshape.turn.up.left"
        case .translate: return "character.bubble"
        }
    }

    var prompt: String {
        switch self {
        case .explain:
            return "Explain what this shows and what matters in it. If it's a chart, table or model, read the actual numbers off it."
        case .summary:
            return "Summarize it in at most 4 bullets."
        case .numbers:
            return "Pull out the key numbers and say in a few words what each one means. Use a short list."
        case .chart:
            return "Read this like a trader: trend and structure, key levels with prices, what any indicators or volume say, and the setup if there is one (entry idea, invalidation, target). Say plainly if there's no edge."
        case .check:
            return "Check it for mistakes: wrong numbers or formulas, inconsistencies, typos, logic that doesn't hold. List each with where it is and the fix. Say so if it all looks right."
        case .reply:
            return "Draft a reply to this message or thread, in the same language it's written in. Only the reply text, ready to send."
        case .translate:
            return "Translate all the text in it. Italian or anything else goes into English; English goes into Italian. Keep the layout."
        }
    }
}
