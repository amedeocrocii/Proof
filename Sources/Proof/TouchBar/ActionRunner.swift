import AppKit
import ApplicationServices
import Carbon

/// Runs one Touch Bar action: finds the text, asks the model, then rewrites the text in
/// place (with undo) or shows the answer in a floating card.
///
/// What text it uses:
/// 1. Your selection, if you selected something.
/// 2. Otherwise the paragraph the cursor is in (or the whole field if that line is empty).
/// 3. In apps Proof can't read (Google Docs in a browser…): the selection, copied and
///    pasted back, with your clipboard restored afterwards.
@MainActor
final class ActionRunner: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working(String)    // action title
        case done(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var canUndo = false

    let answers = AnswerPanel()

    private let settings: AppSettings
    private let tracker: FocusTracker
    private var undoRecord: UndoRecord?
    private var resetWork: DispatchWorkItem?
    private var undoExpiry: DispatchWorkItem?
    private var task: Task<Void, Never>?

    static let maxCharacters = 8000

    private enum UndoRecord {
        /// Proof wrote `after` over `before` at `range` through Accessibility or a verified paste.
        case field(AXElement, NSRange, before: String, after: String)
        /// Pasted over a selection Proof couldn't read directly: undo with the app's own Cmd+Z.
        case appUndo(pid_t)
    }

    private enum Target {
        case field(AXElement, NSRange, String)          // readable field: exact range + text
        case selection(pid_t, String, editable: Bool)   // copied selection (or read-only text)
    }

    init(settings: AppSettings, tracker: FocusTracker) {
        self.settings = settings
        self.tracker = tracker
    }

    var isBusy: Bool { if case .working = phase { return true } else { return false } }

    // MARK: Run

    /// `reading`: true when there's no text field to write into (the Touch Bar's reading mode),
    /// so every action shows its result as an answer.
    func run(_ action: TouchBarAction, reading: Bool) {
        guard !isBusy else { return }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return fail("Click into the app you want to use first")
        }
        guard Permissions.isTrusted else { return fail("Proof needs Accessibility permission") }
        guard !IsSecureEventInputEnabled(), !tracker.focusedIsSecure else {
            return fail("Password field: Proof won't read it")
        }
        guard !settings.capReached else {
            return fail("Monthly cap of \(Pricing.format(settings.monthlyCap)) reached")
        }
        guard let generator = settings.makeGenerator() else { return fail(settings.missingProviderMessage) }

        let showAnswer = reading || action.output == .answer
        phase = .working(action.title)
        resetWork?.cancel()
        if showAnswer { answers.showWorking(action) }

        task = Task { [weak self] in
            guard let self else { return }
            guard let target = await self.findTarget(app: app, reading: reading) else {
                if showAnswer { self.answers.close() }
                return self.fail("Select some text first")
            }
            let text: String
            switch target {
            case .field(_, _, let t): text = t
            case .selection(_, let t, _): text = t
            }
            guard (text as NSString).length <= Self.maxCharacters else {
                if showAnswer { self.answers.close() }
                return self.fail("Too long (8,000 characters max). Select a part of it.")
            }

            do {
                let result = try await self.generate(action, text: text, answer: showAnswer, using: generator)
                if showAnswer {
                    self.answers.show(action, answer: result)
                    self.succeed("\(action.title) ready")
                    return
                }
                let cleaned = Self.matchWhitespace(of: text, to: result)
                guard cleaned != text else { return self.succeed("Already fine, nothing changed") }
                await self.apply(cleaned, to: target, action: action)
            } catch is CancellationError {
                self.phase = .idle
            } catch {
                if showAnswer { self.answers.showError(action, error.localizedDescription) }
                self.fail(Self.short(error))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
        answers.close()
    }

    // MARK: Undo

    func undo() {
        guard let record = undoRecord else { return }
        undoRecord = nil
        canUndo = false
        switch record {
        case .field(let el, let range, let before, let after):
            Task {
                let outcome = await TextReplacer.replace(range: range, original: after, replacement: before, in: el)
                if case .failed(let why) = outcome { self.fail("Couldn't undo: \(why). Try Cmd+Z.") }
                else { self.succeed("Undone") }
            }
        case .appUndo(let pid):
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                return fail("Click back into the app, then press Cmd+Z")
            }
            TextReplacer.postCommand(kVK_ANSI_Z)
            succeed("Undone")
        }
    }

    // MARK: Finding the text

    private func findTarget(app: NSRunningApplication, reading: Bool) async -> Target? {
        let pid = app.processIdentifier
        if !reading, let el = tracker.readableFocusedElement, el.pid == pid,
           CheckEngine.isEditableText(el), let value = el.string(kAXValueAttribute) {
            let ns = value as NSString
            if let sel = el.range(kAXSelectedTextRangeAttribute), sel.length > 0,
               sel.location >= 0, sel.location + sel.length <= ns.length {
                let r = NSRange(location: sel.location, length: sel.length)
                return .field(el, r, ns.substring(with: r))
            }
            let caret = el.range(kAXSelectedTextRangeAttribute)?.location ?? ns.length
            if let p = CheckEngine.split(value).first(where: { caret >= $0.range.location && caret <= NSMaxRange($0.range) }),
               !p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .field(el, p.range, p.text)
            }
            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .field(el, NSRange(location: 0, length: ns.length), value)
            }
            return nil
        }

        // Read the selection through Accessibility, else copy it.
        // Outside reading mode the result is pasted over the selection (Google Docs etc.).
        let focused = AXElement.application(pid: pid).element(kAXFocusedUIElementAttribute)
        if let focused, focused.isSecureTextField { return nil }
        if let s = focused?.string(kAXSelectedTextAttribute), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .selection(pid, s, editable: !reading)
        }
        guard let copied = await copySelection(), !copied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return .selection(pid, copied, editable: !reading)
    }

    private func copySelection() async -> String? {
        let pb = NSPasteboard.general
        let snapshot = PasteboardSnapshot.take()
        let before = pb.changeCount
        TextReplacer.postCommand(kVK_ANSI_C)
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 40_000_000)
            if pb.changeCount != before { break }
        }
        let copied = pb.changeCount != before ? pb.string(forType: .string) : nil
        snapshot.restore()
        return copied
    }

    // MARK: Writing back

    private func apply(_ newText: String, to target: Target, action: TouchBarAction) async {
        switch target {
        case .field(let el, let range, let original):
            let outcome = await TextReplacer.replace(range: range, original: original, replacement: newText, in: el)
            switch outcome {
            case .accessibility, .clipboard:
                let newRange = NSRange(location: range.location, length: (newText as NSString).length)
                remember(.field(el, newRange, before: original, after: newText))
                succeed("\(action.title) done")
            case .failed(let why):
                fail("Couldn't write it back: \(why)")
            }
        case .selection(let pid, _, let editable):
            guard editable else {
                answers.show(action, answer: newText)
                return succeed("\(action.title) ready")
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                answers.show(action, answer: newText)
                return succeed("You switched apps, so here's the result instead")
            }
            Self.paste(newText)
            remember(.appUndo(pid))
            succeed("\(action.title) done")
        }
    }

    /// Puts `text` on the clipboard, presses Cmd+V, then restores what you had copied.
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let snapshot = PasteboardSnapshot.take()
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.writeObjects([item])
        let ours = pb.changeCount
        TextReplacer.postCommand(kVK_ANSI_V)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if pb.changeCount == ours { snapshot.restore() }
        }
    }

    private func remember(_ record: UndoRecord) {
        undoRecord = record
        canUndo = true
        undoExpiry?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.undoRecord = nil
                self?.canUndo = false
            }
        }
        undoExpiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: work)
    }

    // MARK: Model call

    private func generate(_ action: TouchBarAction, text: String, answer: Bool,
                          using generator: TextGenerator) async throws -> String {
        let language = LanguageDetector.detect(text)
        let system = answer ? Self.answerSystem(settings.styleRules) : Self.rewriteSystem(settings.styleRules)
        let user = """
        <task>\(action.instruction)</task>
        <language>\(language)</language>
        <text>
        \(text)
        </text>
        """
        let length = (text as NSString).length
        let maxTokens = min(4096, max(300, Int(Double(length) / 2.2) + 300))
        let result = try await generator.generate(system: system, user: user, maxTokens: maxTokens)
        try Task.checkCancellation()
        UsageStore.shared.record(result.usage, cost: Pricing.cost(result.usage, price: settings.touchBarPrice))
        return Self.clean(result.text, original: text, styleRules: settings.styleRules)
    }

    static func rewriteSystem(_ styleRules: String) -> String {
        """
        You rewrite text for the user, right inside the app they are typing in. You get a task and a text.

        Rules:
        - Reply with the resulting text only. No preamble, no quotes around it, no notes, no markdown fences, no <text> tags.
        - Keep the text's language unless the task is a translation. A mix of Italian and English stays mixed unless the task says otherwise.
        - Keep names, numbers, amounts, dates, tickers, URLs, email addresses, @mentions and code exactly as written.
        - Keep line breaks and list structure unless the task changes them. Never add a greeting or sign-off that wasn't there.
        - If the text already does what the task asks, return it unchanged.

        The user's style rules. Everything you write must follow them:
        \(styleRules)
        """
    }

    static func answerSystem(_ styleRules: String) -> String {
        """
        You help the user with text they selected on their Mac: explaining, summarizing, translating or drafting a reply. You get a task and a text.

        Rules:
        - Answer the task directly. No preamble like "Sure" or "Here is".
        - Plain text. Short paragraphs or lines starting with "- ". No headings, no bold, no tables.
        - Unless the task names a language, answer in the language of the text.
        - Never invent facts that aren't in the text; say so if something can't be known from it.

        The user's style rules. Everything you write must follow them:
        \(styleRules)
        """
    }

    /// Strips what models sometimes wrap around the answer.
    static func clean(_ raw: String, original: String, styleRules: String) -> String {
        var t = Prompt.stripCodeFence(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        for tag in ["<text>", "</text>", "<result>", "</result>"] {
            t = t.replacingOccurrences(of: tag, with: "")
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        let o = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotes: [(Character, Character)] = [("\"", "\""), ("\u{201C}", "\u{201D}"), ("'", "'")]
        for (l, r) in quotes where t.count > 2 && t.first == l && t.last == r
            && !(o.first == l && o.last == r) {
            t = String(t.dropFirst().dropLast())
        }
        if styleRules.lowercased().contains("em dash"), !original.contains("\u{2014}") {
            t = t.replacingOccurrences(of: " \u{2014} ", with: ", ")
                 .replacingOccurrences(of: "\u{2014}", with: ", ")
        }
        return t
    }

    /// Keeps the spaces and line breaks that were around the original paragraph.
    static func matchWhitespace(of original: String, to new: String) -> String {
        let lead = original.prefix { $0.isWhitespace }
        let trail = String(original.reversed().prefix { $0.isWhitespace }.reversed())
        let core = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return original }
        return String(lead) + core + trail
    }

    // MARK: Status

    private func succeed(_ message: String) {
        phase = .done(message)
        resetSoon(after: 2.5)
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        resetSoon(after: 4)
    }

    private func resetSoon(after seconds: Double) {
        resetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.phase = .idle }
        }
        resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private static func short(_ error: Error) -> String {
        let s = error.localizedDescription
        return s.count > 80 ? String(s.prefix(77)) + "…" : s
    }
}
