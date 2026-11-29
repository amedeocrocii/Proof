import AppKit
import SwiftUI

struct SuggestionsView: View {
    @ObservedObject var engine: CheckEngine
    @ObservedObject var usage = UsageStore.shared
    var openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            Divider()
            if engine.suggestions.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(engine.suggestions) { s in
                            SuggestionRow(s: s,
                                          accept: { Task { await engine.accept(s) } },
                                          dismiss: { engine.dismiss(s) })
                            Divider()
                        }
                    }
                }
            }
            if let msg = engine.lastAcceptMessage {
                Divider()
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(msg.hasPrefix("Couldn't") ? Color.red : Color.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
            }
            Divider()
            if !engine.lastCheckSummary.isEmpty {
                Text(engine.lastCheckSummary)
                    .font(.caption2).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 6)
            }
            footer
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
        .frame(minWidth: 380, minHeight: 300)
    }

    private var header: some View {
        HStack(spacing: 8) {
            statusIcon
            VStack(alignment: .leading, spacing: 1) {
                Text(statusTitle).font(.headline)
                if !engine.appName.isEmpty {
                    Text(engine.appName).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if engine.suggestions.contains(where: { $0.category == .correctness }) {
                Button("Accept all correctness fixes") {
                    Task { await engine.acceptAllCorrectness() }
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch engine.status {
        case .checking: ProgressView().controlSize(.small)
        case .error: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
        case .off: Image(systemName: "pause.circle").foregroundStyle(Color.secondary)
        default:
            Image(systemName: engine.suggestions.isEmpty ? "checkmark.circle" : "pencil.circle")
                .foregroundStyle(engine.suggestions.isEmpty ? Color.green : Color.accentColor)
        }
    }

    private var statusTitle: String {
        switch engine.status {
        case .checking: return engine.suggestions.isEmpty ? "Checking…" : "\(engine.suggestions.count) suggestions · checking…"
        case .off(let why): return why
        case .error: return "Check failed"
        case .idle: return "Click into a text field"
        case .ready:
            switch engine.suggestions.count {
            case 0: return "Looks good"
            case 1: return "1 suggestion"
            default: return "\(engine.suggestions.count) suggestions"
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if case .error(let msg) = engine.status {
            VStack(spacing: 8) {
                Text(msg).multilineTextAlignment(.center).foregroundStyle(.secondary)
                HStack {
                    Button("Settings…") { openSettings() }
                    Button("Retry") { engine.retry() }
                }
            }
            .padding()
        } else {
            Text("No suggestions").foregroundStyle(.secondary)
        }
    }

    /// "Last check $0.0001 · Today $0.01 · Month $0.12 · Total $0.40"
    private var usageLine: String {
        let last = usage.lastCheckCost.map { Pricing.format($0) } ?? "-"
        return "Last check \(last) · Today \(Pricing.format(usage.today.cost)) · "
            + "Month \(Pricing.format(usage.thisMonth.cost)) · Total \(Pricing.format(usage.allTimeCost))"
    }

    private var footer: some View {
        HStack {
            Text(usageLine)
                .font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Button { openSettings() } label: { Image(systemName: "gearshape") }
                .buttonStyle(.borderless)
                .help("Settings")
        }
    }
}

struct SuggestionRow: View {
    let s: Suggestion
    let accept: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(s.category.color).frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(visible(s.original))
                        .strikethrough(true, color: s.category.color)
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                    Text(s.replacement.isEmpty ? "(remove)" : visible(s.replacement))
                        .bold()
                }
                .fixedSize(horizontal: false, vertical: true)
                Text("\(s.category.rawValue.capitalized) · \(s.reason)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            VStack(spacing: 4) {
                Button("Accept", action: accept).controlSize(.small)
                Button("Dismiss", action: dismiss).controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// Make leading/trailing spaces visible so "a  b" → "a b" fixes make sense.
    private func visible(_ t: String) -> String {
        t.replacingOccurrences(of: "\n", with: "↵")
    }
}

/// Floating list of suggestions. Never takes focus from the app you are typing in,
/// so Accept writes into the right field.
@MainActor
final class SuggestionsPanelController: NSWindowController {
    init(engine: CheckEngine, openSettings: @escaping () -> Void) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 420),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Proof"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = FirstMouseHostingView(
            rootView: SuggestionsView(engine: engine, openSettings: openSettings))
        panel.setFrameAutosaveName("ProofSuggestionsPanel")
        super.init(window: panel)
        if !panel.setFrameUsingName("ProofSuggestionsPanel") {
            if let screen = NSScreen.main?.visibleFrame {
                panel.setFrameOrigin(NSPoint(x: screen.maxX - 440, y: screen.maxY - 460))
            } else {
                panel.center()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var isVisible: Bool { window?.isVisible ?? false }

    func present() {
        showWindow(nil)
        window?.orderFrontRegardless()
    }

    func toggle() {
        if isVisible { window?.orderOut(nil) } else { present() }
    }
}

/// Buttons respond to the first click even though the panel never becomes active,
/// so one click on Accept is enough.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
