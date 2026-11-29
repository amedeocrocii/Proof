import AppKit
import SwiftUI

struct DebugView: View {
    @ObservedObject var tracker: FocusTracker
    @State private var showText = true
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let s = tracker.snapshot {
                fieldDetails(s)
                textBox(s)
            } else {
                Text(tracker.isRunning ? "Click into a text field in any app." : "Accessibility permission not granted yet.")
                    .foregroundStyle(.secondary)
            }
            Divider()
            appTable
        }
        .padding(14)
        .frame(minWidth: 620, minHeight: 640)
    }

    private var header: some View {
        HStack {
            Label(Permissions.isTrusted ? "Accessibility: granted" : "Accessibility: NOT granted",
                  systemImage: Permissions.isTrusted ? "checkmark.shield" : "exclamationmark.shield")
                .foregroundStyle(Permissions.isTrusted ? Color.green : Color.red)
            Spacer()
            Toggle("Show text", isOn: $showText)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func fieldDetails(_ s: FieldSnapshot) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            row("App", "\(s.appName)  (\(s.bundleID))")
            row("Type", s.appKind.rawValue + (s.accessibilityEnabler.map { "  ·  \($0)" } ?? ""))
            row("Focused element", s.hasFocusedElement
                ? [s.role, s.subrole, s.roleDescription.map { "\"\($0)\"" }].compactMap { $0 }.joined(separator: " / ")
                : "none reported")
            if s.isSecure {
                row("Password", "YES. Not reading this field. \(s.secureReason ?? "")", color: .orange)
            } else if s.hasFocusedElement {
                row("Text field?", yn(s.isTextLike))
                row("Read text", s.canReadValue ? "yes, \(s.characterCount ?? 0) characters" : "no", color: s.canReadValue ? nil : .red)
                row("Write selection", yn(s.selectedRangeSettable && s.selectedTextSettable)
                    + "   (range \(yn(s.selectedRangeSettable)), text \(yn(s.selectedTextSettable)))")
                row("Write whole value", yn(s.valueSettable))
                row("Selection", s.selectedRange.map { "location \($0.location), length \($0.length)" } ?? "-")
                row("Bounds for range", boundsText(s), color: s.boundsAX == nil ? .orange : nil)
            }
        }
        .font(.system(.callout, design: .monospaced))
    }

    private func boundsText(_ s: FieldSnapshot) -> String {
        guard s.supportsBoundsForRange else { return "not supported by this field" }
        guard let ax = s.boundsAX, let ak = s.boundsAppKit else { return "supported, but returned nothing" }
        func r(_ x: CGRect) -> String { String(format: "x %.0f y %.0f w %.0f h %.0f", x.minX, x.minY, x.width, x.height) }
        return "AX \(r(ax))\nAppKit \(r(ak))  on \(s.boundsScreen ?? "?")"
    }

    @ViewBuilder
    private func textBox(_ s: FieldSnapshot) -> some View {
        if showText, let text = s.text {
            VStack(alignment: .leading, spacing: 4) {
                Text(s.textTruncated ? "Text (first \(FocusTracker.maxDisplayedCharacters) characters)" : "Text")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    Text(text.isEmpty ? "(empty)" : text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 140, maxHeight: 240)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
            }
        }
    }

    private var appTable: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Apps seen this session").font(.headline)
                Spacer()
                Button(copied ? "Copied" : "Copy report") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tracker.capabilityReport(), forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                .help("Copies the table below (no text from your fields) so you can paste it to me.")
            }
            Table(tracker.probes.values.sorted { $0.lastSeen > $1.lastSeen }) {
                TableColumn("App") { p in Text(p.appName) }
                TableColumn("Kind") { p in Text(p.kind.rawValue) }
                TableColumn("Read") { p in mark(p.canRead) }.width(40)
                TableColumn("Write") { p in mark(p.canWriteSelection || p.canWriteValue) }.width(44)
                TableColumn("Bounds") { p in mark(p.hasBounds) }.width(50)
                TableColumn("Verdict") { p in Text(p.verdict) }
            }
            .frame(minHeight: 160)
        }
    }

    private func mark(_ ok: Bool) -> some View {
        Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
            .foregroundStyle(ok ? Color.green : Color.red)
    }

    private func yn(_ b: Bool) -> String { b ? "yes" : "no" }

    private func row(_ label: String, _ value: String, color: Color? = nil) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(color ?? Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

/// Floating panel that does not activate Proof when clicked, so the app you are
/// typing in keeps focus and the readout stays live.
@MainActor
final class DebugWindowController: NSWindowController {
    init(tracker: FocusTracker) {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 700),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Proof Debug"
        panel.isFloatingPanel = true
        // Only take keyboard focus if a control that needs typing is clicked, so the
        // app you are testing keeps receiving your keystrokes.
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = FirstMouseHostingView(rootView: DebugView(tracker: tracker))
        panel.setFrameAutosaveName("ProofDebugPanel")
        super.init(window: panel)
        if !panel.setFrameUsingName("ProofDebugPanel") { panel.center() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func present() {
        showWindow(nil)
        window?.orderFrontRegardless()
    }
}
