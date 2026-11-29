import AppKit
import SwiftUI

/// Floating card in the top-right corner for Explain, Summary, Reply, and translations of
/// text you can't edit. Never takes focus, so the app you're in keeps the cursor and
/// "Paste" drops the answer right where you're typing.
@MainActor
final class AnswerPanel: ObservableObject {
    @Published private(set) var title = ""
    @Published private(set) var symbol = "sparkles"
    @Published private(set) var text = ""
    @Published private(set) var working = false
    @Published private(set) var isError = false
    @Published private(set) var copied = false

    private lazy var panel: NSPanel = makePanel()

    var isVisible: Bool { panel.isVisible }
    var hasAnswer: Bool { isVisible && !working && !isError && !text.isEmpty }

    func showWorking(_ action: TouchBarAction) {
        title = action.title
        symbol = action.symbol.isEmpty ? "sparkles" : action.symbol
        text = ""
        working = true
        isError = false
        copied = false
        present()
    }

    func show(_ action: TouchBarAction, answer: String) {
        title = action.title
        symbol = action.symbol.isEmpty ? "sparkles" : action.symbol
        text = answer
        working = false
        isError = false
        copied = false
        present()
    }

    func showError(_ action: TouchBarAction, _ message: String) {
        title = action.title
        text = message
        working = false
        isError = true
        present()
    }

    func copy() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copied = true
    }

    /// Pastes the answer where the cursor is in the front app, then closes.
    func pasteIntoApp() {
        guard !text.isEmpty else { return }
        ActionRunner.paste(text)
        close()
    }

    func close() {
        panel.orderOut(nil)
        working = false
    }

    private func present() {
        let size = NSSize(width: 380, height: 260)
        if !panel.isVisible, let screen = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 12,
                                  width: size.width, height: size.height), display: false)
        }
        panel.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 260),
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
        p.standardWindowButton(.closeButton)?.isHidden = true
        p.standardWindowButton(.miniaturizeButton)?.isHidden = true
        p.standardWindowButton(.zoomButton)?.isHidden = true
        p.minSize = NSSize(width: 300, height: 160)

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        let host = FirstMouseHostingView(rootView: AnswerView(model: self))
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

private struct AnswerView: View {
    @ObservedObject var model: AnswerPanel
    @ObservedObject var usage = UsageStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: model.isError ? "exclamationmark.triangle.fill" : model.symbol)
                    .foregroundStyle(model.isError ? Color.orange : Color.accentColor)
                Text(model.title).font(.system(size: 13, weight: .semibold))
                if model.working { ProgressView().controlSize(.small) }
                Spacer()
                Button { model.close() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Close")
            }
            ScrollView {
                Text(model.working ? "Thinking…" : model.text)
                    .font(.system(size: 13))
                    .foregroundStyle(model.working ? Color.secondary : Color.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text(usage.shortLine).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button(model.copied ? "Copied" : "Copy") { model.copy() }
                    .disabled(model.working || model.isError)
                Button("Paste") { model.pasteIntoApp() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.working || model.isError)
                    .help("Click where you want it in your app first, then Paste")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 12)
    }
}
