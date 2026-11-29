import AppKit
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let tracker = FocusTracker()
    let settings = AppSettings()
    private(set) lazy var engine = CheckEngine(tracker: tracker, settings: settings)

    private var statusBar: StatusBarController?
    private var onboarding: OnboardingWindowController?
    private var debug: DebugWindowController?
    private var suggestionsPanel: SuggestionsPanelController?
    private var settingsWindow: SettingsWindowController?
    private var overlay: OverlayController?
    private lazy var selectionChecker = SelectionChecker(settings: settings)
    private var resumeTimer: Timer?
    private(set) lazy var runner = ActionRunner(settings: settings, tracker: tracker)
    private(set) var touchBar: ProofTouchBar?
    private(set) lazy var look = LookController(settings: settings)
    private var hotkeyBag: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = engine   // connects the engine to the tracker before tracking starts
        installMainMenu()
        overlay = OverlayController(engine: engine, openList: { [weak self] in self?.showSuggestions() })
        statusBar = StatusBarController(app: self)
        touchBar = ProofTouchBar(settings: settings, tracker: tracker, engine: engine, runner: runner,
                                 openSuggestions: { [weak self] in self?.showSuggestions() })
        touchBar?.onLook = { [weak self] in self?.look.start() }
        installHotkeys()
        scheduleResume()
        if Permissions.isTrusted {
            tracker.start()
            touchBar?.start()
            if settings.makeProvider() == nil { showSettings() }
        } else {
            showOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        touchBar?.stop()
        tracker.stop()
    }

    /// ⌃⌥P checking on/off, ⌃⌥K check selected text, ⌃⌥L Look. Re-registered when you change them.
    private func installHotkeys() {
        let register = { [weak self] in
            guard let self else { return }
            HotKeyCenter.shared.register(id: 1, self.settings.toggleShortcut) { [weak self] in self?.toggleChecking() }
            HotKeyCenter.shared.register(id: 2, self.settings.selectionShortcut) { [weak self] in self?.checkSelection() }
            HotKeyCenter.shared.register(id: 3, LookSettings.shared.shortcut) { [weak self] in self?.look.start() }
        }
        register()
        settings.$toggleShortcut.merge(with: settings.$selectionShortcut, LookSettings.shared.$shortcut)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { _ in register() }
            .store(in: &hotkeyBag)
    }

    func lookAtScreen() { look.start() }

    func showOnboarding() {
        if onboarding == nil {
            onboarding = OnboardingWindowController(
                onGranted: { [weak self] in
                    guard let self else { return }
                    self.tracker.start()
                    self.touchBar?.start()
                    self.statusBar?.updateIcon()
                    if self.settings.makeProvider() == nil { self.showSettings() }
                },
                openDebug: { [weak self] in self?.showDebug() })
        }
        onboarding?.present()
    }

    func showDebug() {
        if debug == nil { debug = DebugWindowController(tracker: tracker) }
        if Permissions.isTrusted, !tracker.isRunning { tracker.start() }
        tracker.readsText = true
        tracker.refresh()
        debug?.present()
    }

    func showSuggestions() {
        if suggestionsPanel == nil {
            suggestionsPanel = SuggestionsPanelController(engine: engine,
                                                          openSettings: { [weak self] in self?.showSettings() })
        }
        suggestionsPanel?.present()
    }

    func toggleSuggestions() {
        if suggestionsPanel?.isVisible == true { suggestionsPanel?.toggle() } else { showSuggestions() }
    }

    func showSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(settings: settings, onChange: { [weak self] in
                self?.engine.settingsChanged()
                self?.statusBar?.updateIcon()
            })
        }
        settingsWindow?.present()
    }

    /// Menu-bar-only apps have no Edit menu by default, and without one Cmd+C / Cmd+V /
    /// Cmd+A do nothing in Proof's own text fields (Settings).
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Proof", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    // MARK: On/off, pause, per-app and per-field

    /// The app the user is writing in (never Proof itself).
    var currentAppID: String? {
        guard let id = tracker.currentBundleID, id != Bundle.main.bundleIdentifier else { return nil }
        return id
    }
    var currentAppName: String? { currentAppID == nil ? nil : tracker.currentAppName }

    func toggleChecking() {
        settings.checkingEnabled.toggle()
        if settings.checkingEnabled { settings.pausedUntil = nil }
        refreshState()
        flash(settings.checkingEnabled ? "Proof is on" : "Proof is off")
    }

    func pause(for seconds: TimeInterval) {
        settings.pausedUntil = Date().addingTimeInterval(seconds)
        refreshState()
    }

    /// Until 6:00 the next morning.
    func pauseUntilTomorrow() {
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        settings.pausedUntil = cal.date(bySettingHour: 6, minute: 0, second: 0, of: tomorrow)
        refreshState()
    }

    func resume() {
        settings.pausedUntil = nil
        settings.checkingEnabled = true
        refreshState()
    }

    func toggleCurrentApp() {
        guard let id = currentAppID else { return }
        if settings.disabledApps.contains(id) { settings.disabledApps.remove(id) } else { settings.disabledApps.insert(id) }
        refreshState()
    }

    func toggleCurrentField() {
        if engine.isCurrentFieldDisabled { engine.enableCurrentField() } else { engine.disableCurrentField() }
        statusBar?.updateIcon()
    }

    func checkSelection() {
        selectionChecker.run()
    }

    // MARK: Touch Bar actions (also in the menu bar's Rewrite submenu)

    /// Runs a button on the selection or the paragraph you're in. With no text field
    /// focused, it works on the selected text and shows the result as an answer.
    func runAction(_ id: String) {
        guard let action = TouchBarStore.shared.action(id) else { return }
        let writing = tracker.snapshot?.hasFocusedElement == true && tracker.snapshot?.isTextLike == true
        runner.run(action, reading: !writing)
    }

    func undoLastAction() { runner.undo() }

    private func refreshState() {
        scheduleResume()
        engine.settingsChanged()
        engine.schedule(after: 0)
        statusBar?.updateIcon()
    }

    /// Wakes up when a timed pause ends, so checking resumes without user action.
    private func scheduleResume() {
        resumeTimer?.invalidate()
        resumeTimer = nil
        guard let until = settings.pausedUntil else { return }
        let interval = max(1, until.timeIntervalSinceNow + 0.5)
        resumeTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let u = self.settings.pausedUntil, u <= Date() { self.settings.pausedUntil = nil }
                self.refreshState()
            }
        }
    }

    /// A brief "Proof is on/off" bubble under the menu bar icon.
    private func flash(_ text: String) {
        statusBar?.flash(text)
    }
}

@main
enum ProofMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
