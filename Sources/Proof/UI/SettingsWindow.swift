import AppKit
import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    var onChange: () -> Void

    var body: some View {
        TabView {
            GeneralTab(settings: settings, onChange: onChange)
                .tabItem { Label("General", systemImage: "gearshape") }
            StyleTab(settings: settings)
                .tabItem { Label("Style", systemImage: "textformat") }
            AppsTab(settings: settings)
                .tabItem { Label("Apps", systemImage: "square.grid.2x2") }
            DictionaryTab(onChange: onChange)
                .tabItem { Label("Dictionary", systemImage: "book.closed") }
            TouchBarSettingsTab(settings: settings)
                .tabItem { Label("Touch Bar", systemImage: "rectangle.and.hand.point.up.left") }
            UsageTab(settings: settings)
                .tabItem { Label("Usage", systemImage: "chart.bar") }
        }
        .frame(width: 600, height: 680)
        .onChange(of: settings.provider) { onChange() }
        .onChange(of: settings.anthropicModel) { onChange() }
        .onChange(of: settings.openAIModel) { onChange() }
        .onChange(of: settings.openAIBaseURL) { onChange() }
        .onChange(of: settings.ollamaModel) { onChange() }
        .onChange(of: settings.ollamaBaseURL) { onChange() }
        .onChange(of: settings.maxPerParagraph) { onChange() }
        .onChange(of: settings.checkingEnabled) { onChange() }
        .onChange(of: settings.styleRules) { onChange() }
        .onChange(of: settings.disabledApps) { onChange() }
        .onChange(of: settings.monthlyCap) { onChange() }
    }
}

// MARK: General

private struct GeneralTab: View {
    @ObservedObject var settings: AppSettings
    var onChange: () -> Void

    @State private var anthropicKey = ""
    @State private var openAIKey = ""
    @State private var keySaved = false
    @State private var testResult: String?
    @State private var testing = false
    @ObservedObject private var look = LookSettings.shared
    @State private var canRecord = ScreenCapture.hasPermission

    private var providers: [ProviderKind] {
        ProviderKind.allCases.filter { $0 != .appleOnDevice || AppleOnDevice.isAvailable || settings.provider == $0 }
    }

    var body: some View {
        Form {
            Section("AI provider") {
                Picker("Provider", selection: $settings.provider) {
                    ForEach(providers) { Text($0.label).tag($0) }
                }
                switch settings.provider {
                case .anthropic:
                    keyField(placeholder: "sk-ant-…", text: $anthropicKey, kind: .anthropic)
                    TextField("Model", text: $settings.anthropicModel)
                    note("Default \(AppSettings.defaultAnthropicModel): the fastest and cheapest current Claude model.")
                case .openAICompatible:
                    TextField("Base URL", text: $settings.openAIBaseURL)
                    TextField("Model", text: $settings.openAIModel)
                    keyField(placeholder: "optional", text: $openAIKey, kind: .openAICompatible)
                    note("OpenAI, OpenRouter, LM Studio… Set its prices under Usage to track cost.")
                case .ollama:
                    TextField("Base URL", text: $settings.ollamaBaseURL)
                    TextField("Model", text: $settings.ollamaModel)
                    note("Free and offline. Recommended for this Mac: \(AppSettings.recommendedOllamaModel). Install Ollama from ollama.com, then run: ollama pull \(settings.ollamaModel)")
                case .appleOnDevice:
                    LabeledContent("Status", value: AppleOnDevice.statusText)
                    note("Free and offline, using Apple Intelligence. Quality is lower than Claude; good for private text.")
                }
                if !AppleOnDevice.isAvailable {
                    note("Apple on-device model: \(AppleOnDevice.statusText).")
                }
                HStack {
                    Button(testing ? "Testing…" : "Test") { Task { await test() } }
                        .disabled(testing)
                    if keySaved { Text("Key saved to Keychain").font(.caption).foregroundStyle(.green) }
                    if let testResult {
                        Text(testResult).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(8).textSelection(.enabled)
                    }
                }
            }

            Section("Checking") {
                Toggle("Check as I type", isOn: $settings.checkingEnabled)
                Stepper("Wait \(settings.debounceMs) ms after I stop typing",
                        value: $settings.debounceMs, in: 300...3000, step: 100)
                Stepper("At most \(settings.maxPerParagraph) style suggestions per paragraph",
                        value: $settings.maxPerParagraph, in: 1...8)
            }

            Section("Shortcuts (work in any app)") {
                ShortcutRecorder(title: "Look at screen", shortcut: $look.shortcut)
                ShortcutRecorder(title: "Turn checking on or off", shortcut: $settings.toggleShortcut)
                ShortcutRecorder(title: "Check selected text", shortcut: $settings.selectionShortcut)
            }

            Section("Look at screen") {
                LabeledContent("Screen Recording") {
                    HStack {
                        Text(canRecord ? "Allowed" : "Not allowed yet").foregroundStyle(canRecord ? .green : .orange)
                        if !canRecord {
                            Button("Allow…") {
                                ScreenCapture.requestPermission()
                                ScreenCapture.openPermissionSettings()
                            }
                        }
                    }
                }
                Picker("First question", selection: $look.firstQuestion) {
                    ForEach(LookQuestion.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                if settings.provider == .anthropic {
                    TextField("Model for screenshots", text: $look.model, prompt: Text(settings.anthropicModel))
                    note("Default \(LookSettings.defaultModel): it reads charts, tables and small text much better than Haiku, for about half a cent a look. Follow-ups reuse the cached screenshot and cost less.")
                }
                note("Press \(look.shortcut.display), then drag a box, click a window, or press Return for the whole screen. Only the box you pick is sent, to the provider above, and only when you ask.")
            }
            .onAppear { canRecord = ScreenCapture.hasPermission }

            Section("Controls") {
                note("Everything is in the Proof icon in the menu bar: the on/off switch, Pause, Disable in this app or field, Check Selected Text (for apps Proof can't read, like Google Docs: select text, then choose it from the icon), and Rewrite. On the Touch Bar: live fixes and the rewrite buttons, set up under Touch Bar.")
            }

            Section {
                note("Only the paragraph being checked (plus a little text around it) is sent, and only to the provider above. With Ollama or Apple's model nothing leaves your Mac. Your text is never written to disk; API keys live in the macOS Keychain.")
            }
        }
        .formStyle(.grouped)
    }

    private func keyField(placeholder: String, text: Binding<String>, kind: ProviderKind) -> some View {
        LabeledContent("API key") {
            HStack {
                SecureField(settings.apiKey(for: kind) == nil ? placeholder : "Saved in Keychain", text: text)
                Button("Save") {
                    settings.setAPIKey(text.wrappedValue, for: kind)
                    text.wrappedValue = ""
                    keySaved = true
                    onChange()
                }
                .disabled(text.wrappedValue.isEmpty)
            }
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        guard let provider = settings.makeProvider() else {
            testResult = settings.missingProviderMessage
            return
        }
        let sample = "I has went to the store yesterday and buyed three apple."
        let req = CheckRequest(
            paragraphs: [ParagraphPayload(id: 1, text: sample, language: "en", contextBefore: "", contextAfter: "")],
            maxPerParagraph: settings.maxPerParagraph, styleRules: settings.styleRules)
        do {
            let r = try await provider.check(req)
            let cost = Pricing.cost(r, price: settings.price)
            UsageStore.shared.record(r, cost: cost)
            testResult = "OK: \(r.issues.count) issues found in a test sentence · cost \(Pricing.format(cost))"
            if r.issues.isEmpty { testResult! += "\nModel answered: \(r.rawPreview)" }
        } catch {
            testResult = error.localizedDescription
        }
    }
}

// MARK: Style

private struct StyleTab: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section("Style rules (added to the model's instructions)") {
                TextEditor(text: $settings.styleRules)
                    .font(.body)
                    .frame(minHeight: 220)
                Button("Restore defaults") { settings.styleRules = AppSettings.defaultStyleRules }
                    .controlSize(.small)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Apps

private struct AppsTab: View {
    @ObservedObject var settings: AppSettings

    private struct RunningApp: Identifiable {
        let id: String
        let name: String
    }

    private var runningApps: [RunningApp] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> RunningApp? in
                guard let id = app.bundleIdentifier else { return nil }
                return RunningApp(id: id, name: app.localizedName ?? id)
            }
            .filter { !settings.disabledApps.contains($0.id) && $0.id != Bundle.main.bundleIdentifier }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section("Proof is off in these apps") {
                ForEach(settings.disabledApps.sorted(by: { Self.name($0) < Self.name($1) }), id: \.self) { id in
                    HStack {
                        Text(Self.name(id))
                        Text(id).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Turn on") { _ = settings.disabledApps.remove(id) }.controlSize(.small)
                    }
                }
                Menu("Turn off in another app…") {
                    ForEach(runningApps) { app in
                        Button(app.name) { _ = settings.disabledApps.insert(app.id) }
                    }
                }
                Button("Restore defaults") { settings.disabledApps = AppSettings.defaultDisabledApps }
                    .controlSize(.small)
            }
            Section {
                Text("You can also use the menu bar icon: Disable in [app] or Disable in this field only. Password fields are never read, whatever this list says.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    static func name(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

// MARK: Dictionary

private struct DictionaryTab: View {
    @ObservedObject var list = IgnoreList.shared
    var onChange: () -> Void
    @State private var newWord = ""

    var body: some View {
        Form {
            Section("Never flag these words or phrases") {
                HStack {
                    TextField("Add a word, name or phrase", text: $newWord)
                        .onSubmit(add)
                    Button("Add", action: add).disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if list.items.isEmpty {
                    Text("Empty. Use Always ignore on a suggestion card, or add words here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(list.sorted, id: \.self) { word in
                    HStack {
                        Text(word)
                        Spacer()
                        Button("Remove") { list.remove(word); onChange() }.controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func add() {
        list.add(newWord)
        newWord = ""
        onChange()
    }
}

// MARK: Usage

private struct UsageTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var usage = UsageStore.shared
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section("Spending") {
                row("Last check", usage.lastCheckCost.map { Pricing.format($0) } ?? "-")
                row("Today", "\(Pricing.format(usage.today.cost)) · \(usage.today.checks) checks · \(usage.today.input + usage.today.output) tokens")
                row("This month", "\(Pricing.format(usage.thisMonth.cost)) · \(usage.thisMonth.checks) checks · \(usage.thisMonth.input + usage.thisMonth.output) tokens")
                row("All time", Pricing.format(usage.allTimeCost))
                if usage.thisMonth.input > 0 {
                    let share = Double(usage.thisMonth.cached) / Double(usage.thisMonth.input) * 100
                    row("Served from cache", String(format: "%.0f%% of input this month", share))
                }
            }

            Section("Monthly cap") {
                LabeledContent("Pause checking at") {
                    TextField("USD", value: $settings.monthlyCap, format: .currency(code: "USD"))
                        .frame(width: 100)
                        .multilineTextAlignment(.trailing)
                }
                Text(settings.capReached
                     ? "Cap reached: checking is paused until next month or until you raise the cap. Ollama and Apple's model are free and keep working."
                     : "When this month's spending reaches the cap, checking pauses automatically. Local providers are exempt. 0 = no cap.")
                    .font(.caption).foregroundStyle(settings.capReached ? Color.orange : Color.secondary)
            }

            Section("Prices for an OpenAI-compatible endpoint (USD per million tokens)") {
                LabeledContent("Input") {
                    TextField("0", value: $settings.customInputPrice, format: .number).frame(width: 100)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent("Output") {
                    TextField("0", value: $settings.customOutputPrice, format: .number).frame(width: 100)
                        .multilineTextAlignment(.trailing)
                }
                Text("Claude prices are built in. Leave these at 0 if you don't use a custom endpoint.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Button("Reset usage history", role: .destructive) { confirmReset = true }
                    .confirmationDialog("Reset all usage totals?", isPresented: $confirmReset) {
                        Button("Reset", role: .destructive) { usage.resetAll() }
                    }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) { Text(value).monospacedDigit() }
    }
}

private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}

@MainActor
final class SettingsWindowController: NSWindowController {
    init(settings: AppSettings, onChange: @escaping () -> Void) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "Proof Settings"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SettingsView(settings: settings, onChange: onChange))
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
