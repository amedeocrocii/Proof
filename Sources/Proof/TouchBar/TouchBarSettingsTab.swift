import AppKit
import Carbon
import SwiftUI

/// Settings → Touch Bar: when it shows, and every button (edit, reorder, add your own).
struct TouchBarSettingsTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var store = TouchBarStore.shared
    @ObservedObject var agenda = Agenda.shared
    @State private var confirmReset = false
    @State private var appID = ""

    var body: some View {
        Form {
            Section("Touch Bar") {
                Toggle("Show Proof's Touch Bar", isOn: $store.enabled)
                Group {
                    Toggle("Tap fn to switch between the normal bar and Proof's", isOn: $store.fnToggle)
                    Toggle("Normal bar is Apple's real one (off: Proof's copy, switches instantly)", isOn: $store.realAppleBar)
                    Toggle("Home: buttons for the app in front (Chrome, Spotify, Excel, Zoom…)", isOn: $store.showAppControls)
                    Toggle("Home: the song playing (Spotify, Music)", isOn: $store.showNowPlaying)
                    Toggle("Home: CPU, memory and battery", isOn: $store.showStats)
                    Toggle("Clipboard page (last 12 things you copied, kept in memory only)", isOn: $store.showClipboard)
                    Toggle("Calendar page (choose which calendars below)", isOn: $store.showCalendar)
                    Toggle("Call buttons come up by themselves in Zoom, Meet and Teams calls", isOn: $store.autoCallPage)
                    Toggle("Open the AI buttons by themselves while I type", isOn: $store.autoOpenWhileTyping)
                    Toggle("Show live suggestions as buttons (tap to accept)", isOn: $store.showSuggestions)
                }
                .disabled(!store.enabled)
                tbNote("You start on Apple's normal bar. Tap fn once for Proof's bar, once more to go back. Set System Settings → Keyboard → \"Press fn key to\" to Do Nothing so macOS doesn't also react to the tap. On Proof's bar every widget opens its own page; swipe the row to see more.")
                if settings.provider == .anthropic {
                    LabeledContent("Model for buttons") {
                        TextField(settings.anthropicModel, text: $store.anthropicModelOverride)
                            .frame(width: 200)
                    }
                    tbNote("Empty = same model as checking (\(settings.anthropicModel)). For better rewrites put claude-sonnet-5-5 here: about 20 times the price of Haiku, still well under a cent per paragraph.")
                }
                LabeledContent("Status", value: TouchBarSPI.statusLine)
            }

            Section("Calendars on the Touch Bar") {
                if agenda.hasDesk {
                    Toggle("Same calendars as Desk (plus Desk's Blackboard feed)", isOn: $agenda.followDesk)
                }
                switch agenda.access {
                case .granted:
                    ForEach(agenda.calendars) { c in
                        Toggle(isOn: Binding(get: { c.on }, set: { agenda.setCalendar(c.id, on: $0) })) {
                            HStack(spacing: 6) {
                                Circle().fill(Color(nsColor: c.color)).frame(width: 9, height: 9)
                                Text(c.title)
                                if !c.source.isEmpty { Text(c.source).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    .disabled(agenda.hasDesk && agenda.followDesk)
                    tbNote(agenda.hasDesk && agenda.followDesk
                           ? "Following Desk: change which calendars show in Desk's Calendar settings and the Touch Bar follows. Turn this off to pick here instead."
                           : "Only ticked calendars show on the bar. Google calendars start on; the old IB calendar, holidays and birthdays start off.")
                case .unknown:
                    Button("Connect Calendar") { agenda.connect() }
                case .denied:
                    Button("Calendar access is off: open System Settings") { agenda.connect() }
                }
            }
            .disabled(!store.enabled || !store.showCalendar)
            .onAppear { agenda.reload() }

            Section("Buttons (top to bottom = left to right)") {
                ForEach($store.actions) { $action in
                    ActionRow(action: $action, store: store)
                }
                HStack {
                    Button("Add a button") { store.addCustom() }
                    Spacer()
                    Button("Reset all buttons", role: .destructive) { confirmReset = true }
                        .controlSize(.small)
                        .confirmationDialog("Put every button back to how it came?", isPresented: $confirmReset) {
                            Button("Reset", role: .destructive) { store.resetAll() }
                        }
                }
                tbNote("Replace buttons rewrite your selection, or the paragraph the cursor is in if nothing is selected. Answer buttons show the result in a card at the top right, with Copy and Paste. \"Also when reading\" puts the button on the bar when you're not in a text field, for example with text selected on a web page or in a PDF.")
            }

            Section("App buttons") {
                Picker("App", selection: $appID) {
                    Text("Choose an app").tag("")
                    ForEach(appChoices, id: \.self) { id in Text(Self.name(id)).tag(id) }
                }
                if !appID.isEmpty {
                    let builtIns = AppControls.builtIn(for: appID)
                    if !builtIns.isEmpty {
                        Toggle("Built-in buttons: \(builtIns.map(\.title).joined(separator: ", "))", isOn: Binding(
                            get: { !store.hiddenBuiltIns.contains(appID) },
                            set: { on in if on { store.hiddenBuiltIns.remove(appID) } else { store.hiddenBuiltIns.insert(appID) } }))
                    }
                    ForEach(store.customButtons.filter { $0.bundleID == appID }) { b in
                        CustomButtonRow(button: binding(b.id)) { store.customButtons.removeAll { $0.id == b.id } }
                    }
                    Button("Add a button for \(Self.name(appID))") {
                        store.customButtons.append(CustomAppButton(bundleID: appID, title: "New", symbol: "star",
                                                                   shortcut: Shortcut(keyCode: UInt32(kVK_ANSI_N), modifiers: UInt32(cmdKey))))
                    }
                }
                tbNote("Pick an app, add a button, give it a name and an SF Symbol, click the shortcut and press the keys it should send. It shows up on Proof's bar whenever that app is in front.")
            }

            Section("Checks") {
                ForEach(Array(TouchBarSPI.diagnostics.enumerated()), id: \.offset) { _, item in
                    HStack {
                        Image(systemName: item.1 ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(item.1 ? Color.green : Color.orange)
                        Text(item.0)
                    }
                }
                tbNote("These are private macOS calls (the ones MTMR, Pock and BetterTouchTool use). If one shows a cross after a macOS update, the menu bar icon's Rewrite submenu still runs every button.")
            }
        }
        .formStyle(.grouped)
    }
}

extension TouchBarSettingsTab {
    /// Running apps plus any app you already made buttons for.
    var appChoices: [String] {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap(\.bundleIdentifier)
        let ids = Set(running).union(store.customButtons.map(\.bundleID))
        return ids.sorted { Self.name($0).localizedCaseInsensitiveCompare(Self.name($1)) == .orderedAscending }
    }

    func binding(_ id: UUID) -> Binding<CustomAppButton> {
        Binding(
            get: { store.customButtons.first { $0.id == id } ?? CustomAppButton(bundleID: "", title: "", symbol: "", shortcut: .toggleDefault) },
            set: { new in if let i = store.customButtons.firstIndex(where: { $0.id == id }) { store.customButtons[i] = new } })
    }

    static func name(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}

private struct CustomButtonRow: View {
    @Binding var button: CustomAppButton
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: button.symbol.isEmpty ? "command" : button.symbol).frame(width: 18)
                TextField("Name", text: $button.title)
                TextField("SF Symbol", text: $button.symbol).frame(width: 150)
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
            }
            ShortcutRecorder(title: "Sends", shortcut: $button.shortcut)
        }
        .padding(.vertical, 2)
    }
}

private struct ActionRow: View {
    @Binding var action: TouchBarAction
    @ObservedObject var store: TouchBarStore
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Button name", text: $action.title)
                TextField("SF Symbol (optional)", text: $action.symbol)
                Picker("Result", selection: $action.output) {
                    ForEach(TouchBarAction.Output.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Also when reading (no text field)", isOn: $action.whileReading)
                Text("Instruction to the model").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $action.instruction)
                    .font(.body)
                    .frame(minHeight: 70)
                HStack {
                    Button("Move left") { store.move(action.id, by: -1) }
                    Button("Move right") { store.move(action.id, by: 1) }
                    Spacer()
                    if action.builtIn {
                        Button("Restore") { store.restoreBuiltIn(action.id) }
                    } else {
                        Button("Delete", role: .destructive) { store.remove(action.id) }
                    }
                }
                .controlSize(.small)
            }
            .padding(.vertical, 4)
        } label: {
            HStack(spacing: 8) {
                Toggle("", isOn: $action.enabled).labelsHidden().toggleStyle(.checkbox)
                Image(systemName: action.symbol.isEmpty ? "textformat" : action.symbol)
                    .frame(width: 18)
                    .foregroundStyle(action.output == .answer ? Color.indigo : Color.accentColor)
                Text(action.title.isEmpty ? "Untitled" : action.title)
                Text(action.output == .answer ? "answer" : "replace")
                    .font(.caption).foregroundStyle(.secondary)
                if action.whileReading {
                    Image(systemName: "book").font(.caption).foregroundStyle(.secondary).help("Also when reading")
                }
            }
        }
    }
}

private func tbNote(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
}
