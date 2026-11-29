import AppKit
import ApplicationServices
import Carbon
import SwiftUI

/// Fallback for apps whose text Proof can't read (Google Docs, canvases, some Electron
/// apps): select text, choose Check Selected Text in the menu bar, review, replace.
@MainActor
final class SelectionChecker: ObservableObject {
    struct Item: Identifiable {
        let id = UUID()
        let range: NSRange          // in the selected text
        let original: String
        let replacement: String
        let category: IssueCategory
        let reason: String
        var isOn = true
    }

    @Published var items: [Item] = []
    @Published var status = ""
    @Published var busy = false
    @Published var selectedText = ""

    private let settings: AppSettings
    private var targetPID: pid_t?
    private lazy var panel: NSPanel = makePanel()

    init(settings: AppSettings) {
        self.settings = settings
    }

    // MARK: Check

    func run() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        targetPID = app.processIdentifier
        items = []
        selectedText = ""
        show()

        guard !IsSecureEventInputEnabled() else { return finish("Secure input is on; Proof won't read this.") }
        let focused = AXElement.application(pid: app.processIdentifier).element(kAXFocusedUIElementAttribute)
        if let focused, focused.isSecureTextField { return finish("That's a password field.") }
        guard !settings.capReached else {
            return finish("Monthly cap of \(Pricing.format(settings.monthlyCap)) reached. Raise it in Settings → Usage.")
        }
        guard let provider = settings.makeProvider() else { return finish(settings.missingProviderMessage) }

        busy = true
        status = "Reading selection…"
        Task {
            let text = await readSelection(focused)
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return finish("Select some text first, then choose Check Selected Text again.")
            }
            guard (text as NSString).length <= 8000 else { return finish("Selection is too long (8,000 characters max).") }
            selectedText = text
            status = "Checking…"
            await check(text, provider: provider)
        }
    }

    private func readSelection(_ el: AXElement?) async -> String? {
        if let s = el?.string(kAXSelectedTextAttribute), !s.isEmpty { return s }
        // Fallback: copy the selection, then put the clipboard back.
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

    private func check(_ text: String, provider: CheckProvider) async {
        let paragraphs = CheckEngine.split(text).filter { CheckEngine.isCheckable($0.text) }.prefix(12)
        let payloads = paragraphs.enumerated().map { i, p in
            ParagraphPayload(id: i + 1, text: p.text, language: p.language, contextBefore: "", contextAfter: "")
        }
        let request = CheckRequest(paragraphs: Array(payloads), maxPerParagraph: settings.maxPerParagraph,
                                   styleRules: settings.styleRules)
        do {
            let result = try await provider.check(request)
            UsageStore.shared.record(result, cost: Pricing.cost(result, price: settings.price))
            var found: [Item] = []
            for (i, p) in paragraphs.enumerated() {
                let raw = result.issues.filter {
                    $0.paragraphID == i + 1 || TextLocator.actualText(of: $0.original, in: p.text) != nil
                }
                let cleaned = IssueFilter.clean(raw, paragraph: p, maxPer: settings.maxPerParagraph,
                                                styleRules: settings.styleRules)
                var taken: [NSRange] = []
                for issue in cleaned where !IgnoreList.shared.contains(issue.original) {
                    guard let rel = TextLocator.locate(issue, in: p.text),
                          !taken.contains(where: { NSIntersectionRange($0, rel).length > 0 }) else { continue }
                    taken.append(rel)
                    found.append(Item(range: NSRange(location: p.range.location + rel.location, length: rel.length),
                                      original: issue.original, replacement: issue.replacement,
                                      category: issue.category, reason: issue.reason))
                }
            }
            items = found.sorted { $0.range.location < $1.range.location }
            finish(items.isEmpty ? "Looks good. Nothing to fix." : "")
        } catch {
            finish(error.localizedDescription)
        }
    }

    private func finish(_ message: String) {
        busy = false
        status = message
    }

    // MARK: Replace

    var correctedText: String {
        let ns = NSMutableString(string: selectedText)
        for item in items.filter(\.isOn).sorted(by: { $0.range.location > $1.range.location }) {
            ns.replaceCharacters(in: item.range, with: item.replacement)
        }
        return ns as String
    }

    func replaceSelection() {
        guard let pid = targetPID, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            status = "Click back into the app (keep the text selected), then try again."
            return
        }
        let corrected = correctedText
        let snapshot = PasteboardSnapshot.take()
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(corrected, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.writeObjects([item])
        let ours = pb.changeCount
        TextReplacer.postCommand(kVK_ANSI_V)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                if pb.changeCount == ours { snapshot.restore() }
                self?.close()
            }
        }
    }

    // MARK: Panel

    func close() { panel.orderOut(nil) }

    private func show() {
        if let screen = NSScreen.main?.visibleFrame, !panel.isVisible {
            let mouse = NSEvent.mouseLocation
            let x = min(max(mouse.x - 200, screen.minX + 8), screen.maxX - 420)
            let y = min(max(mouse.y - 380, screen.minY + 8), screen.maxY - 380)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 360),
                        styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = "Proof: check selection"
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = FirstMouseHostingView(rootView: SelectionView(model: self))
        return p
    }
}

struct SelectionView: View {
    @ObservedObject var model: SelectionChecker
    @ObservedObject var usage = UsageStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.busy ? model.status : (model.items.isEmpty ? model.status : "\(model.items.count) suggestions"))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach($model.items) { $item in
                        Toggle(isOn: $item.isOn) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(item.original)
                                        .strikethrough(true, color: item.category.color)
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                                    Text(item.replacement.isEmpty ? "(remove)" : item.replacement).bold()
                                }
                                Text("\(item.category.rawValue.capitalized) · \(item.reason)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.checkbox)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        Divider()
                    }
                }
            }
            if !model.busy, !model.items.isEmpty, !model.status.isEmpty {
                Text(model.status).font(.caption).foregroundStyle(.orange).padding(.horizontal, 12).padding(.top, 6)
            }
            HStack {
                Text(usage.shortLine).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Close") { model.close() }
                Button("Replace selection") { model.replaceSelection() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy || !model.items.contains(where: \.isOn))
            }
            .controlSize(.small)
            .padding(12)
        }
        .frame(minWidth: 380, minHeight: 300)
    }
}
