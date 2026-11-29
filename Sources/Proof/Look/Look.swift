import AppKit
import SwiftUI

/// LOOK: press ⌃⌥L (or use the menu bar / Touch Bar), box anything on screen, get it explained
/// in a floating card. Ask follow-ups or tap a quick question; the screenshot stays attached,
/// so follow-ups are cheap and know what you're looking at.
@MainActor
final class LookController: ObservableObject {
    struct Turn: Identifiable {
        let id = UUID()
        let question: String
        let title: String?
        let symbol: String
        var answer = ""
        var working = true
        var error: String?
    }

    enum State { case idle, capturing, needsPermission, ready }

    @Published private(set) var state: State = .idle
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var thumbnail: NSImage?
    @Published private(set) var source = ""
    @Published private(set) var sessionCost = 0.0
    @Published var draft = ""
    @Published private(set) var copied = false

    private let settings: AppSettings
    private let overlay = LookOverlay()
    private lazy var panel: NSPanel = makePanel()
    private var image: (data: Data, mediaType: String)?
    private var context = ""
    private var task: Task<Void, Never>?
    private var previousApp: NSRunningApplication?

    init(settings: AppSettings) {
        self.settings = settings
    }

    var busy: Bool { turns.last?.working == true }
    var modelName: String { settings.makeVision().0?.displayName ?? "" }

    /// The headline from the first answer ("# MNQ 5m, failed breakout").
    var headline: String {
        guard let first = turns.first?.answer, first.hasPrefix("#") else { return "Look" }
        let line = first.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let h = line.trimmingCharacters(in: CharacterSet(charactersIn: "# ")).trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? "Look" : h
    }

    /// An answer without its headline line.
    static func body(_ answer: String) -> String {
        guard answer.hasPrefix("#") else { return answer }
        guard let nl = answer.firstIndex(of: "\n") else { return "" }
        return String(answer[answer.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Flow

    func start() {
        guard state != .capturing else { return }
        guard ScreenCapture.hasPermission else {
            ScreenCapture.requestPermission()
            state = .needsPermission
            present(near: nil)
            return
        }
        state = .capturing
        previousApp = NSWorkspace.shared.frontmostApplication
        if previousApp?.processIdentifier == ProcessInfo.processInfo.processIdentifier { previousApp = nil }
        let wasVisible = panel.isVisible
        panel.orderOut(nil)

        Task {
            do {
                let shots = try await ScreenCapture.captureAll()
                let windows = ScreenCapture.windows()
                guard !shots.isEmpty else { throw ProviderError.badResponse("no screens to capture") }
                NSApp.activate(ignoringOtherApps: true)
                overlay.run(shots, windows: windows) { [weak self] sel in
                    guard let self else { return }
                    self.previousApp?.activate()
                    if let sel { self.begin(sel) } else {
                        self.state = self.turns.isEmpty ? .idle : .ready
                        if wasVisible { self.panel.orderFrontRegardless() }
                    }
                }
            } catch {
                state = ScreenCapture.hasPermission ? .ready : .needsPermission
                turns = [Turn(question: "", title: nil, symbol: "exclamationmark.triangle", working: false,
                              error: "Couldn't capture the screen: \(error.localizedDescription)")]
                present(near: nil)
            }
        }
    }

    private func begin(_ sel: LookSelection) {
        guard let cg = sel.shot.crop(sel.rect), let encoded = ScreenCapture.encode(cg) else {
            state = .idle
            return
        }
        LookFlash.show(sel.globalRect)
        task?.cancel()
        image = encoded
        thumbnail = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        if let w = sel.window {
            source = w.title.isEmpty ? w.app : "\(w.app) · \(w.title)"
            context = "This is from \(w.app)" + (w.title.isEmpty ? "." : ", window \"\(w.title)\".")
        } else {
            source = ""
            context = ""
        }
        turns = []
        sessionCost = 0
        draft = ""
        state = .ready
        present(near: sel.globalRect)
        let q = LookSettings.shared.firstQuestion
        ask(q.prompt, title: q.title, symbol: q.symbol)
    }

    func ask(_ q: LookQuestion) { ask(q.prompt, title: q.title, symbol: q.symbol) }

    func sendDraft() {
        let q = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        draft = ""
        ask(q, title: nil, symbol: "text.bubble")
    }

    private func ask(_ question: String, title: String?, symbol: String) {
        guard let image, !busy else { return }
        if settings.capReached {
            turns.append(Turn(question: question, title: title, symbol: symbol, working: false,
                              error: "Monthly cap of \(Pricing.format(settings.monthlyCap)) reached (Settings → Usage)."))
            return
        }
        let (vision, problem) = settings.makeVision()
        guard let vision else {
            turns.append(Turn(question: question, title: title, symbol: symbol, working: false, error: problem))
            return
        }
        turns.append(Turn(question: question, title: title, symbol: symbol))
        let index = turns.count - 1

        // The conversation so far: first question carries the context and the screenshot.
        var convo: [VisionTurn] = []
        for (i, t) in turns.enumerated() {
            let q = i == 0 && !context.isEmpty ? "\(context)\n\n\(t.question)" : t.question
            convo.append(VisionTurn(role: .user, text: i == 0 ? q : "\(q)\n\n(Follow-up: no headline line.)"))
            if i < index, !t.answer.isEmpty { convo.append(VisionTurn(role: .assistant, text: t.answer)) }
        }
        let system = Self.system(settings.styleRules)
        let price = settings.lookPrice
        task = Task { [weak self] in
            do {
                let result = try await vision.ask(system: system, image: image.data, mediaType: image.mediaType,
                                                  turns: convo, maxTokens: 1200) { [weak self] text in
                    guard let self, self.turns.indices.contains(index) else { return }
                    self.turns[index].answer = text
                }
                guard let self else { return }
                let cost = Pricing.cost(result.usage, price: price)
                UsageStore.shared.record(result.usage, cost: cost)
                self.sessionCost += cost
                if self.turns.indices.contains(index) {
                    self.turns[index].answer = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.turns[index].working = false
                }
            } catch {
                guard let self, self.turns.indices.contains(index) else { return }
                self.turns[index].working = false
                if !(error is CancellationError) { self.turns[index].error = error.localizedDescription }
            }
        }
    }

    func stop() {
        task?.cancel()
        if let i = turns.indices.last, turns[i].working {
            turns[i].working = false
            if turns[i].answer.isEmpty { turns[i].error = "Stopped" }
        }
    }

    func copyLast() {
        guard let t = turns.last(where: { !$0.answer.isEmpty }) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(Self.plain(Self.body(t.answer)), forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            MainActor.assumeIsolated { self?.copied = false }
        }
    }

    /// Markdown markers out, for pasting into plain text fields.
    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
    }

    func close() {
        stop()
        panel.orderOut(nil)
    }

    func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    static func system(_ styleRules: String) -> String {
        """
        You are Look, built into Proof on the user's Mac. The user drew a box around part of their screen and asks about it. You get that screenshot, and the app and window it came from when known.

        How to answer:
        - First line: "# " and a 3 to 7 word headline saying what this is, e.g. "# MNQ 5-minute chart, failed breakout" or "# DCF sheet, WACC input". Follow-up answers skip the headline.
        - Then answer the question directly. Be concrete: read the actual numbers, labels, prices, dates and names off the image instead of describing it in general terms.
        - Keep it short: under 150 words unless the question needs more. Short paragraphs or "- " bullets. **Bold** only the few things that matter most. No tables and no other headings.
        - If part of it is cut off, blurry or too small to read, say so rather than guess. Never invent anything that isn't in the image.
        - Charts and markets: trend, structure, key levels with prices, what any indicators or volume show. Spreadsheets and models: what's being computed, the key outputs, anything that looks wrong. Text, email and chat: the point and what, if anything, needs doing. Code and errors: what's wrong and the fix.
        - Write in the language of the user's question (English by default), unless they ask for a translation.

        The user's style rules:
        \(styleRules)
        """
    }

    // MARK: Panel

    private func present(near rect: NSRect?) {
        let size = panel.frame.size == .zero ? NSSize(width: 430, height: 470) : panel.frame.size
        let screen = rect.flatMap { r in NSScreen.screens.first { $0.frame.intersects(r) } } ?? NSScreen.main
        guard let vf = screen?.visibleFrame else { return }
        var origin: NSPoint
        if let r = rect {
            var x = r.maxX + 14
            if x + size.width > vf.maxX - 8 { x = r.minX - 14 - size.width }
            if x < vf.minX + 8 { x = vf.maxX - size.width - 16 }
            let top = min(r.maxY, vf.maxY - 8)
            origin = NSPoint(x: x, y: max(vf.minY + 8, top - size.height))
        } else {
            origin = NSPoint(x: vf.maxX - size.width - 16, y: vf.maxY - size.height - 12)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 430, height: 470),
                        styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView, .resizable, .utilityWindow],
                        backing: .buffered, defer: false)
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.isFloatingPanel = true
        p.level = .floating
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { p.standardWindowButton(b)?.isHidden = true }
        p.minSize = NSSize(width: 340, height: 260)

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        let host = FirstMouseHostingView(rootView: LookView(model: self))
        host.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            host.topAnchor.constraint(equalTo: effect.topAnchor),
            host.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        p.contentView = effect
        return p
    }
}

// MARK: - The card

private struct LookView: View {
    @ObservedObject var model: LookController
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.state == .needsPermission {
                permission
            } else {
                header
                Divider().opacity(0.5)
                conversation
                Divider().opacity(0.5)
                footer
            }
        }
    }

    // Header: thumbnail, headline, where it came from, actions.
    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            if let img = model.thumbnail {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 46, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.18)))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.headline)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                Text(model.source.isEmpty ? "Your screen" : model.source)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            iconButton("viewfinder", help: "Box something else (\(LookSettings.shared.shortcut.display))") { model.start() }
            iconButton(model.copied ? "checkmark" : "doc.on.doc", help: "Copy the answer") { model.copyLast() }
            iconButton("xmark", help: "Close (esc)") { model.close() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(model.turns.enumerated()), id: \.element.id) { i, t in
                        TurnView(turn: t, first: i == 0).id(t.id)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .onChange(of: model.turns.last?.answer) { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.turns.count) { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(LookQuestion.allCases) { q in
                        Button { model.ask(q) } label: {
                            Label(q.title, systemImage: q.symbol)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.white.opacity(0.09)))
                                .overlay(Capsule().stroke(Color.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .disabled(model.busy)
                    }
                }
            }
            HStack(spacing: 8) {
                TextField("Ask a follow-up…", text: $model.draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($inputFocused)
                    .onSubmit { model.sendDraft() }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(inputFocused ? Color.accentColor.opacity(0.7) : Color.white.opacity(0.12)))
                if model.busy {
                    Button { model.stop() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 20))
                    }
                    .buttonStyle(.plain)
                    .help("Stop")
                } else {
                    Button { model.sendDraft() } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 20))
                            .foregroundStyle(model.draft.isEmpty ? Color.secondary : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.draft.isEmpty)
                }
            }
            HStack {
                Text(model.modelName).lineLimit(1)
                Spacer()
                Text("this look \(Pricing.format(model.sessionCost))")
            }
            .font(.system(size: 9.5))
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private var permission: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "rectangle.dashed.badge.record").font(.system(size: 22)).foregroundStyle(Color.accentColor)
                Text("Let Proof see your screen").font(.system(size: 15, weight: .semibold))
                Spacer()
                iconButton("xmark", help: "Close") { model.close() }.keyboardShortcut(.cancelAction)
            }
            Text("Look needs Screen Recording permission to take the screenshot you box. It only captures when you press the shortcut, and only the box you draw is sent, to the AI provider you picked in Settings.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Label("Open System Settings → Privacy & Security → Screen & System Audio Recording", systemImage: "1.circle.fill")
                Label("Turn on Proof", systemImage: "2.circle.fill")
                Label("Reopen Proof, then press \(LookSettings.shared.shortcut.display)", systemImage: "3.circle.fill")
            }
            .font(.system(size: 12))
            Spacer()
            HStack {
                Button("Open System Settings") { ScreenCapture.openPermissionSettings() }
                    .buttonStyle(.borderedProminent)
                Button("Reopen Proof") { model.relaunch() }
                Spacer()
            }
        }
        .padding(18)
    }

    private func iconButton(_ symbol: String, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 26, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }
}

private struct TurnView: View {
    let turn: LookController.Turn
    let first: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !turn.question.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: turn.symbol).font(.system(size: 10, weight: .semibold))
                    Text(turn.title ?? turn.question).font(.system(size: 11, weight: .semibold)).lineLimit(2)
                }
                .foregroundStyle(turn.title == nil ? Color.primary : Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.accentColor.opacity(turn.title == nil ? 0.08 : 0.14)))
            }
            if let error = turn.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let shown = LookController.body(turn.answer)
            if shown.isEmpty, turn.working {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(first ? "Looking…" : "Thinking…").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            } else if !shown.isEmpty {
                Text(Self.render(shown))
                    .font(.system(size: 13))
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Markdown the model writes (bold, italics, code, bullets), kept to what reads well in a card.
    static func render(_ s: String) -> AttributedString {
        let bulleted = s.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- ") || t.hasPrefix("* ") { return "•  " + t.dropFirst(2) }
            return String(line)
        }.joined(separator: "\n")
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: bulleted, options: opts)) ?? AttributedString(bulleted)
    }
}
