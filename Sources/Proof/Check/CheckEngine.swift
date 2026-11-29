import AppKit
import ApplicationServices
import CryptoKit
import NaturalLanguage
import SwiftUI

enum IssueCategory: String, CaseIterable {
    case correctness, clarity, concision, tone

    /// Grammarly-style colours: red, blue, blue, purple.
    var color: Color {
        switch self {
        case .correctness: return Color(red: 0.89, green: 0.22, blue: 0.21)
        case .clarity, .concision: return Color(red: 0.16, green: 0.45, blue: 0.93)
        case .tone: return Color(red: 0.55, green: 0.30, blue: 0.85)
        }
    }
}

/// An issue as cached for one paragraph's exact text.
struct CachedIssue {
    let original: String
    let replacement: String
    let category: IssueCategory
    let reason: String
    let contextBefore: String
    let contextAfter: String
}

struct Suggestion: Identifiable, Equatable {
    let id: String
    var range: NSRange          // UTF-16 range in the field's current text
    let original: String
    let replacement: String
    let category: IssueCategory
    let reason: String
}

struct TextParagraph {
    let text: String
    let range: NSRange          // UTF-16, excluding the line break
    let language: String
}

/// Watches the focused field, checks changed paragraphs after a pause in typing,
/// and keeps the suggestion list for the current field.
@MainActor
final class CheckEngine: ObservableObject {
    enum Status: Equatable {
        case idle
        case off(String)
        case checking
        case ready
        case error(String)
    }

    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var status: Status = .idle
    @Published private(set) var appName = ""
    @Published private(set) var sessionInputTokens = 0       // uncached input
    @Published private(set) var sessionCacheReadTokens = 0
    @Published private(set) var sessionCacheWriteTokens = 0
    @Published private(set) var sessionOutputTokens = 0
    @Published var lastAcceptMessage: String?
    /// One line about the last check, e.g. "2 paragraphs · model found 5 · showing 5".
    /// Never contains your text.
    @Published private(set) var lastCheckSummary = ""

    /// The overlay listens here to move underlines on scroll, resize and window moves.
    var onGeometryChange: (() -> Void)?


    private let tracker: FocusTracker
    private let settings: AppSettings

    private var cache: [String: [CachedIssue]] = [:]      // paragraph key -> issues (memory only)
    private var inFlight: Set<String> = []
    private var dismissed: Set<String> = []
    private var debounce: DispatchWorkItem?
    private(set) var checkedElement: AXElement?
    private var lastErrorKeys: Set<String> = []
    private var relocateWork: DispatchWorkItem?
    private var lastEditAt = Date.distantPast
    private let ignoreList = IgnoreList.shared
    /// Fields switched off with "Disable in this field only" (this session only).
    private var disabledFields: Set<String> = []

    static let contextChars = 150
    /// While the caret sits in an unfinished sentence, wait this long before sending it.
    static let unfinishedSentenceWait: TimeInterval = 2.5
    static let maxParagraphLength = 6000


    init(tracker: FocusTracker, settings: AppSettings) {
        self.tracker = tracker
        self.settings = settings
        tracker.onFieldEvent = { [weak self] event in self?.fieldEvent(event) }
    }

    // MARK: Triggers

    private func fieldEvent(_ event: FocusTracker.FieldEvent) {
        switch event {
        case .focusChanged:
            suggestions = []
            checkedElement = nil
            lastAcceptMessage = nil
            schedule(after: 0.3)
        case .valueChanged:
            lastEditAt = Date()
            relocateSoon()
            schedule(after: Double(settings.debounceMs) / 1000)
        case .geometryChanged:
            onGeometryChange?()
        }
    }

    /// Cheap, local: re-reads the field and moves existing suggestions to where their
    /// text is now. Suggestions in the paragraph being edited disappear until it is
    /// re-checked. No network.
    private func relocateSoon() {
        relocateWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.relocate() }
        }
        relocateWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func relocate() {
        guard let el = checkedElement, el == tracker.readableFocusedElement,
              let text = el.string(kAXValueAttribute) else { return }
        rebuildSuggestions(text: text, paragraphs: Self.split(text))
    }

    func schedule(after seconds: Double) {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.run() }
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Debounced so typing in the style-rules box doesn't trigger a check per keystroke.
    func settingsChanged() {
        lastErrorKeys.removeAll()
        schedule(after: 1.5)
    }

    // MARK: Check

    private func run() {
        appName = tracker.currentAppName ?? ""
        guard settings.checkingEnabled else { return setOff("Proof is turned off") }
        if let until = settings.pausedUntil, until > Date() {
            return setOff("Paused until \(until.formatted(date: .omitted, time: .shortened))")
        }
        if settings.capReached {
            return setOff("Monthly cap of \(Pricing.format(settings.monthlyCap)) reached")
        }
        guard let bundleID = tracker.currentBundleID else { return setOff("") }
        if settings.disabledApps.contains(bundleID) {
            return setOff("Off in \(appName)")
        }
        if let el = tracker.readableFocusedElement, disabledFields.contains(Self.fieldKey(el, bundleID)) {
            return setOff("Off in this field")
        }
        guard let el = tracker.readableFocusedElement else {
            suggestions = []
            checkedElement = nil
            status = tracker.focusedIsSecure ? .off("Password field, not reading") : .idle
            return
        }
        guard Self.isEditableText(el), let text = el.string(kAXValueAttribute) else {
            suggestions = []
            checkedElement = nil
            status = .idle
            return
        }
        checkedElement = el

        let paragraphs = Self.split(text)
        rebuildSuggestions(text: text, paragraphs: paragraphs)

        let fingerprint = settings.resultFingerprint
        // Token saver: don't send the sentence you're still in the middle of.
        let caret = el.range(kAXSelectedTextRangeAttribute)?.location
        let sinceEdit = Date().timeIntervalSince(lastEditAt)
        var deferred = false
        let pending = paragraphs.enumerated().filter { _, p in
            let key = Self.key(p, fingerprint)
            guard Self.isCheckable(p.text), cache[key] == nil, !inFlight.contains(key),
                  !lastErrorKeys.contains(key) else { return false }
            if let caret, caret >= p.range.location, caret <= NSMaxRange(p.range),
               !Self.endsSentence(p.text), sinceEdit < Self.unfinishedSentenceWait {
                deferred = true
                return false
            }
            return true
        }
        if deferred {
            schedule(after: Self.unfinishedSentenceWait - sinceEdit + 0.05)
        }
        guard !pending.isEmpty else {
            if inFlight.isEmpty {
                if case .error = status {} else { status = .ready }
            }
            return
        }
        guard let provider = settings.makeProvider() else {
            status = .error(settings.missingProviderMessage)
            return
        }

        let batch = Array(pending.prefix(settings.provider.paragraphsPerRequest))
        var payloads: [ParagraphPayload] = []
        var keysByID: [Int: (key: String, paragraph: TextParagraph)] = [:]
        let ns = text as NSString
        for (n, item) in batch.enumerated() {
            let p = item.element
            let id = n + 1
            let key = Self.key(p, fingerprint)
            keysByID[id] = (key, p)
            inFlight.insert(key)
            let beforeStart = max(0, p.range.location - Self.contextChars)
            let before = ns.substring(with: NSRange(location: beforeStart, length: p.range.location - beforeStart))
            let afterStart = NSMaxRange(p.range)
            let afterLen = min(Self.contextChars, ns.length - afterStart)
            let after = afterLen > 0 ? ns.substring(with: NSRange(location: afterStart, length: afterLen)) : ""
            payloads.append(ParagraphPayload(
                id: id, text: p.text, language: p.language,
                contextBefore: before.trimmingCharacters(in: .whitespacesAndNewlines),
                contextAfter: after.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        status = .checking
        let request = CheckRequest(paragraphs: payloads, maxPerParagraph: settings.maxPerParagraph,
                                   styleRules: settings.styleRules)
        let maxPer = settings.maxPerParagraph
        let rules = settings.styleRules
        let price = settings.price

        Task { [weak self] in
            do {
                let result = try await provider.check(request)
                guard let self else { return }
                self.sessionInputTokens += result.inputTokens
                self.sessionCacheReadTokens += result.cacheReadTokens
                self.sessionCacheWriteTokens += result.cacheWriteTokens
                self.sessionOutputTokens += result.outputTokens
                UsageStore.shared.record(result, cost: Pricing.cost(result, price: price))
                // Assign each issue to its paragraph. If the model mislabels the paragraph
                // id, fall back to the paragraph that actually contains the text.
                let ordered = keysByID.sorted { $0.key < $1.key }
                var byID: [Int: [RawIssue]] = [:]
                var unplaced = 0
                for issue in result.issues {
                    if let entry = keysByID[issue.paragraphID],
                       TextLocator.actualText(of: issue.original, in: entry.paragraph.text) != nil {
                        byID[issue.paragraphID, default: []].append(issue)
                    } else if let match = ordered.first(where: {
                        TextLocator.actualText(of: issue.original, in: $0.value.paragraph.text) != nil
                    }) {
                        byID[match.key, default: []].append(issue)
                    } else {
                        unplaced += 1
                    }
                }
                var kept = 0
                for (id, entry) in keysByID {
                    let cleaned = IssueFilter.clean(byID[id] ?? [], paragraph: entry.paragraph,
                                                    maxPer: maxPer, styleRules: rules)
                    kept += cleaned.count
                    self.cache[entry.key] = cleaned
                    self.inFlight.remove(entry.key)
                }
                let n = keysByID.count
                var summary = "Last check: \(n) paragraph\(n == 1 ? "" : "s") · model found \(result.issues.count) · kept \(kept)"
                if unplaced > 0 { summary += " · \(unplaced) not found in text" }
                self.lastCheckSummary = summary
                self.status = .ready
            } catch {
                guard let self else { return }
                for (_, entry) in keysByID {
                    self.inFlight.remove(entry.key)
                    self.lastErrorKeys.insert(entry.key)    // don't hammer a failing provider
                }
                self.status = .error(error.localizedDescription)
            }
            // Re-read the field: picks up the new results and any paragraphs still waiting.
            guard let self else { return }
            if let current = self.tracker.readableFocusedElement, current == self.checkedElement {
                self.run()
            }
        }
    }

    private func setOff(_ reason: String) {
        suggestions = []
        checkedElement = nil
        status = reason.isEmpty ? .idle : .off(reason)
    }

    /// Clear errors and try again (menu / panel button).
    func retry() {
        lastErrorKeys.removeAll()
        if case .error = status { status = .idle }
        schedule(after: 0)
    }

    // MARK: Suggestions

    private func rebuildSuggestions(text: String, paragraphs: [TextParagraph]) {
        let fingerprint = settings.resultFingerprint
        var result: [Suggestion] = []
        for p in paragraphs {
            guard let issues = cache[Self.key(p, fingerprint)] else { continue }
            var taken: [NSRange] = []
            for issue in issues {
                if ignoreList.contains(issue.original) { continue }
                guard let rel = TextLocator.locate(issue, in: p.text) else { continue }
                if taken.contains(where: { NSIntersectionRange($0, rel).length > 0 }) { continue }
                taken.append(rel)
                let id = Self.hash("\(p.text)|\(rel.location)|\(issue.original)|\(issue.replacement)")
                if dismissed.contains(id) { continue }
                result.append(Suggestion(
                    id: id,
                    range: NSRange(location: p.range.location + rel.location, length: rel.length),
                    original: issue.original, replacement: issue.replacement,
                    category: issue.category, reason: issue.reason))
            }
        }
        suggestions = result.sorted { $0.range.location < $1.range.location }
    }

    func dismiss(_ s: Suggestion) {
        dismissed.insert(s.id)
        suggestions.removeAll { $0.id == s.id }
    }

    /// "Disable in this field only": remembered until Proof quits.
    func disableCurrentField() {
        guard let el = tracker.readableFocusedElement, let bundleID = tracker.currentBundleID else { return }
        disabledFields.insert(Self.fieldKey(el, bundleID))
        schedule(after: 0)
    }

    func enableCurrentField() {
        guard let el = tracker.readableFocusedElement, let bundleID = tracker.currentBundleID else { return }
        disabledFields.remove(Self.fieldKey(el, bundleID))
        schedule(after: 0)
    }

    var isCurrentFieldDisabled: Bool {
        guard let el = tracker.readableFocusedElement, let bundleID = tracker.currentBundleID else { return false }
        return disabledFields.contains(Self.fieldKey(el, bundleID))
    }

    /// Identifies a field by its app and accessibility labels (no text content).
    static func fieldKey(_ el: AXElement, _ bundleID: String) -> String {
        [bundleID, el.string(kAXRoleAttribute), el.string(kAXSubroleAttribute), el.string("AXIdentifier"),
         el.string(kAXTitleAttribute), el.string(kAXDescriptionAttribute), el.string("AXPlaceholderValue")]
            .map { $0 ?? "" }.joined(separator: "|")
    }

    func alwaysIgnore(_ s: Suggestion) {
        ignoreList.add(s.original)
        suggestions.removeAll { ignoreList.contains($0.original) }
    }

    func accept(_ s: Suggestion) async {
        guard let el = checkedElement else { lastAcceptMessage = "The field is no longer focused"; return }
        let rekey = prepareRekey(after: s, in: el)
        let outcome = await TextReplacer.replace(range: s.range, original: s.original,
                                                 replacement: s.replacement, in: el)
        switch outcome {
        case .accessibility, .clipboard:
            if case .clipboard = outcome {
                lastAcceptMessage = "Replaced via paste (this app ignores direct edits)"
            } else {
                lastAcceptMessage = nil
            }
            rekey?()
            suggestions.removeAll { $0.id == s.id }
        case .failed(let why):
            lastAcceptMessage = "Couldn't replace: \(why)"
        }
    }

    /// Token saver: after a fix, the paragraph's text changes, which would normally
    /// mean sending it again. Instead, carry the paragraph's other known issues over
    /// to its new text.
    private func prepareRekey(after s: Suggestion, in el: AXElement) -> (() -> Void)? {
        guard let text = el.string(kAXValueAttribute) else { return nil }
        let fingerprint = settings.resultFingerprint
        guard let p = Self.split(text).first(where: {
            s.range.location >= $0.range.location && NSMaxRange(s.range) <= NSMaxRange($0.range)
        }) else { return nil }
        let oldKey = Self.key(p, fingerprint)
        guard let issues = cache[oldKey] else { return nil }
        let rel = NSRange(location: s.range.location - p.range.location, length: s.range.length)
        guard NSMaxRange(rel) <= (p.text as NSString).length else { return nil }
        let newText = (p.text as NSString).replacingCharacters(in: rel, with: s.replacement)
        let newParagraph = TextParagraph(text: newText, range: p.range, language: LanguageDetector.detect(newText))
        let remaining = issues.filter { !($0.original == s.original && $0.replacement == s.replacement) }
        return { [weak self] in
            self?.cache[Self.key(newParagraph, fingerprint)] = remaining
        }
    }

    /// Applies from the end of the text backwards so earlier ranges stay valid.
    func acceptAllCorrectness() async {
        let targets = suggestions.filter { $0.category == .correctness }
            .sorted { $0.range.location > $1.range.location }
        for s in targets {
            await accept(s)
            if case .some(let msg) = lastAcceptMessage, msg.hasPrefix("Couldn't") { break }
        }
    }

    // MARK: Helpers

    static func isEditableText(_ el: AXElement) -> Bool {
        let roles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"]
        if roles.contains(el.string(kAXRoleAttribute) ?? "") { return true }
        return el.isSettable(kAXValueAttribute) || el.isSettable(kAXSelectedTextAttribute)
    }

    static func endsSentence(_ s: String) -> Bool {
        guard let last = s.trimmingCharacters(in: .whitespaces).last else { return false }
        return ".!?…:;)\"'”’".contains(last)
    }

    static func isCheckable(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 3, (t as NSString).length <= maxParagraphLength else { return false }
        return t.rangeOfCharacter(from: .letters) != nil
    }

    /// Paragraphs longer than this are checked in sentence-aligned chunks, so a long essay
    /// paragraph is never skipped and editing one sentence only re-sends its chunk.
    static let chunkLength = 1200

    static func split(_ text: String) -> [TextParagraph] {
        let ns = text as NSString
        var out: [TextParagraph] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byParagraphs) { sub, range, _, _ in
            guard let sub else { return }
            if range.length <= chunkLength {
                out.append(TextParagraph(text: sub, range: range, language: LanguageDetector.detect(sub)))
            } else {
                out.append(contentsOf: chunks(of: ns, paragraph: range))
            }
        }
        return out
    }

    /// Groups whole sentences into chunks of up to `chunkLength` characters.
    private static func chunks(of ns: NSString, paragraph: NSRange) -> [TextParagraph] {
        var result: [TextParagraph] = []
        var start = paragraph.location
        var end = paragraph.location
        func flush() {
            guard end > start else { return }
            let r = NSRange(location: start, length: end - start)
            let t = ns.substring(with: r)
            result.append(TextParagraph(text: t, range: r, language: LanguageDetector.detect(t)))
            start = end
        }
        ns.enumerateSubstrings(in: paragraph, options: [.bySentences, .substringNotRequired]) { _, _, enclosing, _ in
            if NSMaxRange(enclosing) - start > chunkLength, end > start { flush() }
            end = NSMaxRange(enclosing)
        }
        end = NSMaxRange(paragraph)
        flush()
        return result
    }

    static func key(_ p: TextParagraph, _ fingerprint: String) -> String {
        hash("\(fingerprint)|\(p.language)|\(p.text)")
    }

    static func hash(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Language

enum LanguageDetector {
    private static var cache: [String: String] = [:]

    /// Per paragraph, limited to English and Italian. Cached per text, since the field is
    /// re-split on every pause in typing.
    static func detect(_ text: String) -> String {
        if let hit = cache[text] { return hit }
        let result = detectUncached(text)
        if cache.count > 400 { cache.removeAll(keepingCapacity: true) }
        cache[text] = result
        return result
    }

    private static func detectUncached(_ text: String) -> String {
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.english, .italian]
        r.processString(text)
        let h = r.languageHypotheses(withMaximum: 2)
        let en = h[.english] ?? 0
        let it = h[.italian] ?? 0
        if en > 0.25 && it > 0.25 && text.split(separator: " ").count > 6 { return "mixed en/it" }
        if en == 0 && it == 0 { return "unknown" }
        return en >= it ? "en" : "it"
    }

    /// Only for replacements of 4+ words; nil when unsure.
    static func confidentLanguage(_ text: String) -> String? {
        guard text.split(separator: " ").count >= 4 else { return nil }
        let r = NLLanguageRecognizer()
        r.languageConstraints = [.english, .italian]
        r.processString(text)
        let h = r.languageHypotheses(withMaximum: 2)
        if (h[.english] ?? 0) > 0.85 { return "en" }
        if (h[.italian] ?? 0) > 0.85 { return "it" }
        return nil
    }
}

// MARK: - Locating the model's text (never trust its positions)

enum TextLocator {
    /// Same-length character swaps, so ranges in the normalised text map 1:1 back.
    private static func normalize(_ s: String) -> String {
        String(s.map { c -> Character in
            switch c {
            case "\u{2019}", "\u{2018}", "\u{02BC}": return "'"
            case "\u{201C}", "\u{201D}": return "\""
            case "\u{00A0}", "\u{202F}": return " "
            default: return c
            }
        })
    }

    /// The model's `original` as it actually appears in `text` (exact match first, then
    /// tolerant of curly/straight quotes and non-breaking spaces). nil if absent.
    static func actualText(of original: String, in text: String) -> String? {
        guard !original.isEmpty else { return nil }
        if text.contains(original) { return original }
        let nt = normalize(text) as NSString
        let r = nt.range(of: normalize(original), options: .literal)
        guard r.location != NSNotFound,
              (nt as String).utf16.count == (text as NSString).length else { return nil }
        return (text as NSString).substring(with: r)
    }

    /// Finds `issue.original` in the paragraph. With several matches, picks the one
    /// whose surroundings best match the model's context_before / context_after.
    static func locate(_ issue: CachedIssue, in paragraph: String) -> NSRange? {
        let ns = paragraph as NSString
        guard !issue.original.isEmpty else { return nil }
        var matches: [NSRange] = []
        var search = NSRange(location: 0, length: ns.length)
        while search.length > 0 {
            let r = ns.range(of: issue.original, options: [.literal], range: search)
            if r.location == NSNotFound { break }
            matches.append(r)
            let next = r.location + max(r.length, 1)
            search = NSRange(location: next, length: ns.length - next)
        }
        if matches.count <= 1 { return matches.first }

        func score(_ r: NSRange) -> Int {
            let before = ns.substring(to: r.location)
            let after = ns.substring(from: NSMaxRange(r))
            return commonSuffix(before, issue.contextBefore) + commonPrefix(after, issue.contextAfter)
        }
        return matches.max { score($0) < score($1) }
    }

    private static func commonSuffix(_ a: String, _ b: String) -> Int {
        zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.count
    }
    private static func commonPrefix(_ a: String, _ b: String) -> Int {
        zip(a, b).prefix { $0 == $1 }.count
    }
}

// MARK: - Guards against bad suggestions

enum IssueFilter {
    private static let protectedPattern = try! NSRegularExpression(pattern:
        #"(https?://\S+|www\.\S+|[\w.+-]+@[\w-]+\.\w+(?:\.\w+)*|@\w+(?:\.\w+)*|#\w+|\$[A-Za-z]{1,6}\b|\b[A-Z]{2,6}\b|`[^`]+`|\d(?:[\d.,:/]*\d)?%?)"#)

    static func clean(_ raw: [RawIssue], paragraph: TextParagraph, maxPer: Int, styleRules: String) -> [CachedIssue] {
        let noEmDash = styleRules.lowercased().contains("em dash")
        var out: [CachedIssue] = []
        var styleCount = 0
        var correctnessCount = 0
        for item in raw {
            // Use the text exactly as it appears in the field (the model may have
            // straightened a curly apostrophe or a non-breaking space).
            guard !item.original.isEmpty,
                  let actual = TextLocator.actualText(of: item.original, in: paragraph.text) else { continue }
            let r = RawIssue(paragraphID: item.paragraphID, original: actual, replacement: item.replacement,
                             category: item.category, reason: item.reason,
                             contextBefore: item.contextBefore, contextAfter: item.contextAfter)
            guard r.original != r.replacement else { continue }
            // Names, numbers, URLs, tickers, @mentions, code must survive untouched.
            let protectedBefore = tokens(in: r.original)
            let protectedAfter = tokens(in: r.replacement)
            guard protectedBefore == protectedAfter else { continue }
            // Never move a paragraph into the other language.
            if paragraph.language == "en" || paragraph.language == "it",
               let lang = LanguageDetector.confidentLanguage(r.replacement), lang != paragraph.language { continue }
            if noEmDash, r.replacement.contains("\u{2014}"), !r.original.contains("\u{2014}") { continue }
            let category = IssueCategory(rawValue: r.category.lowercased()) ?? .correctness
            // The limit applies to style suggestions; real errors are always shown (up to 12).
            if category == .correctness {
                guard correctnessCount < 12 else { continue }
                correctnessCount += 1
            } else {
                guard styleCount < maxPer else { continue }
                styleCount += 1
            }
            out.append(CachedIssue(
                original: r.original, replacement: r.replacement, category: category,
                reason: r.reason, contextBefore: r.contextBefore, contextAfter: r.contextAfter))
        }
        return out
    }

    private static func tokens(in s: String) -> [String] {
        let ns = s as NSString
        return protectedPattern.matches(in: s, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }.sorted()
    }
}

// MARK: - Always ignore (personal dictionary, Settings → Dictionary)

/// Words or phrases the user chose to always ignore. Stored in UserDefaults because the
/// user explicitly added them; nothing else from your text is saved.
@MainActor
final class IgnoreList: ObservableObject {
    static let shared = IgnoreList()
    private let key = "ignoreList"
    @Published private(set) var items: Set<String>

    init() {
        items = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    var sorted: [String] { items.sorted() }

    func contains(_ s: String) -> Bool { items.contains(Self.norm(s)) }

    func add(_ s: String) {
        let n = Self.norm(s)
        guard !n.isEmpty else { return }
        items.insert(n)
        persist()
    }

    func remove(_ s: String) {
        items.remove(Self.norm(s))
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(Array(items).sorted(), forKey: key)
    }

    private static func norm(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
