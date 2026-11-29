import AppKit
import ApplicationServices
import SwiftUI

enum Permissions {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Adds Proof to the Accessibility list (switched off) and shows the system prompt.
    static func requestTrust() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
final class OnboardingModel: ObservableObject {
    @Published var trusted = Permissions.isTrusted
    private var timer: Timer?
    var onGranted: (() -> Void)?

    /// Checks the permission once a second, only while this window is open and
    /// only until access is granted.
    func startWatching() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Permissions.isTrusted
                if now != self.trusted {
                    self.trusted = now
                    if now { self.onGranted?() }
                }
                if now { self.stopWatching() }
            }
        }
    }

    func stopWatching() {
        timer?.invalidate()
        timer = nil
    }

    func grant() {
        Permissions.requestTrust()
        Permissions.openAccessibilitySettings()
    }
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    var openDebug: () -> Void
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Proof").font(.title2).bold()
                    Text("One permission and you're set.").foregroundStyle(.secondary)
                }
            }

            Text("Proof reads the text field you're typing in so it can check your writing. macOS only allows that for apps you approve under Accessibility.")
                .fixedSize(horizontal: false, vertical: true)

            step(1, "Click the button below. System Settings opens on Privacy & Security → Accessibility.")
            Button("Open Accessibility Settings") { model.grant() }
                .controlSize(.large)
                .padding(.leading, 30)
            step(2, "Find Proof in the list and turn its switch on. macOS asks for your password or Touch ID.")
            step(3, "If Proof isn't in the list, click +, open Applications, choose Proof, click Open.")

            HStack(spacing: 8) {
                Image(systemName: model.trusted ? "checkmark.circle.fill" : "hourglass")
                    .foregroundStyle(model.trusted ? Color.green : Color.secondary)
                Text(model.trusted ? "Access granted. Proof is watching text fields." : "Waiting for permission…")
                    .bold(model.trusted)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))

            Text("Proof never reads password fields. In this version nothing leaves your Mac and nothing is written to disk.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Open Debug Window") { openDebug() }
                    .disabled(!model.trusted)
                Button(model.trusted ? "Done" : "Later") { close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)")
                .font(.caption.bold())
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.accentColor.opacity(0.2)))
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    let model = OnboardingModel()

    init(onGranted: @escaping () -> Void, openDebug: @escaping () -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "Set up Proof"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        model.onGranted = onGranted
        let view = OnboardingView(model: model, openDebug: openDebug, close: { [weak window] in window?.close() })
        window.contentViewController = NSHostingController(rootView: view)
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func present() {
        model.trusted = Permissions.isTrusted
        model.startWatching()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        model.stopWatching()
    }
}
