import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private weak var app: AppDelegate?
    private var bag: Set<AnyCancellable> = []

    init(app: AppDelegate) {
        self.app = app
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        updateIcon()
        // Keep the icon honest when a pause ends, the cap is hit, or settings change.
        app.settings.objectWillChange
            .merge(with: app.engine.objectWillChange)
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &bag)
    }

    private enum State { case needsPermission, on, off, paused, capped, appOff }

    private var state: State {
        guard let app else { return .on }
        let s = app.settings
        if !Permissions.isTrusted { return .needsPermission }
        if !s.checkingEnabled { return .off }
        if s.isPaused { return .paused }
        if s.capReached { return .capped }
        if let id = app.currentAppID, s.disabledApps.contains(id) { return .appOff }
        return .on
    }

    /// On: seal. Off or paused: a clearly different pause symbol, dimmed. Setup needed: triangle.
    func updateIcon() {
        let st = state
        let name: String
        switch st {
        case .needsPermission: name = "exclamationmark.triangle"
        case .on: name = "checkmark.seal"
        case .appOff: name = "checkmark.seal"
        case .off, .paused, .capped: name = "pause.circle.fill"
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Proof")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.appearsDisabled = st == .off || st == .paused || st == .capped || st == .appOff
        item.button?.toolTip = "Proof: " + statusText(st)
    }

    private var flashPanel: NSPanel?
    private var flashHide: DispatchWorkItem?

    /// Short bubble under the menu bar icon after turning Proof on or off.
    func flash(_ text: String) {
        updateIcon()
        guard let button = item.button, let window = button.window else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 24, height: 26)
        let iconFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let origin = NSPoint(x: iconFrame.midX - size.width / 2, y: iconFrame.minY - size.height - 6)

        let panel: NSPanel
        if let existing = flashPanel {
            panel = existing
        } else {
            panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.hasShadow = true
            panel.collectionBehavior = [.canJoinAllSpaces, .transient]
            flashPanel = panel
        }
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 8
        label.frame.origin = NSPoint(x: 12, y: (size.height - label.frame.height) / 2)
        bg.addSubview(label)
        panel.contentView = bg
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }

        flashHide?.cancel()
        let hide = DispatchWorkItem { [weak panel] in
            guard let panel else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 },
                                                 completionHandler: { panel.orderOut(nil) })
        }
        flashHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: hide)
    }

    private func statusText(_ st: State) -> String {
        guard let app else { return "" }
        switch st {
        case .needsPermission: return "needs Accessibility permission"
        case .on: return "on"
        case .off: return "off"
        case .paused:
            guard let until = app.settings.pausedUntil else { return "paused" }
            let sameDay = Calendar.current.isDateInToday(until)
            return "paused until " + until.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
        case .capped: return "paused, monthly cap of \(Pricing.format(app.settings.monthlyCap)) reached"
        case .appOff: return "off in \(app.currentAppName ?? "this app")"
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        updateIcon()
        guard let app else { return }
        let s = app.settings

        // Control Center-style header: status and a big on/off switch.
        let header = NSMenuItem()
        let host = NSHostingView(rootView: MenuHeader(
            settings: s,
            status: { [weak self] in self.map { $0.statusText($0.state) } ?? "" },
            toggle: { [weak self, weak menu] in
                menu?.cancelTracking()
                self?.app?.toggleChecking()
            }))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        header.view = host
        menu.addItem(header)
        menu.addItem(.separator())

        if s.isPaused {
            menu.addItem(makeItem("Resume", #selector(resume)))
        } else if s.checkingEnabled {
            let pause = NSMenuItem(title: "Pause", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(makeItem("For 30 minutes", #selector(pause30)))
            sub.addItem(makeItem("For 1 hour", #selector(pause60)))
            sub.addItem(makeItem("Until tomorrow", #selector(pauseTomorrow)))
            pause.submenu = sub
            menu.addItem(pause)
        }

        if let id = app.currentAppID, let name = app.currentAppName {
            menu.addItem(.separator())
            if s.disabledApps.contains(id) {
                menu.addItem(makeItem("Enable in \(name)", #selector(toggleApp)))
            } else {
                menu.addItem(makeItem("Disable in \(name)", #selector(toggleApp)))
                let field = app.engine.isCurrentFieldDisabled
                menu.addItem(makeItem(field ? "Enable in this field" : "Disable in this field only",
                                      #selector(toggleField)))
            }
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("Check Selected Text", #selector(checkSelection)))
        let look = makeItem("Look at Screen…", #selector(lookAtScreen))
        look.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: nil)
        if let eq = LookSettings.shared.shortcut.menuEquivalent {
            look.keyEquivalent = eq.key
            look.keyEquivalentModifierMask = eq.flags
        }
        menu.addItem(look)
        menu.addItem(rewriteMenu())
        menu.addItem(touchBarMenu())
        menu.addItem(makeItem("Show Suggestions", #selector(openSuggestions)))
        menu.addItem(makeItem("Settings…", #selector(openSettings), key: ","))

        menu.addItem(.separator())
        menu.addItem(makeItem("Show Debug Window", #selector(openDebug)))
        menu.addItem(makeItem("Set Up Accessibility…", #selector(openOnboarding)))
        menu.addItem(makeItem("Quit Proof", #selector(quit), key: "q"))
    }

    /// Every Touch Bar button, for Macs (or moments) without the Touch Bar.
    private func rewriteMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Rewrite", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let store = TouchBarStore.shared
        let replace = store.writeActions.filter { $0.output == .replace }
        let answer = store.writeActions.filter { $0.output == .answer }
        let header = NSMenuItem(title: "Selection, or the paragraph you're in", action: nil, keyEquivalent: "")
        header.isEnabled = false
        sub.addItem(header)
        for a in replace { sub.addItem(actionItem(a)) }
        if !answer.isEmpty {
            sub.addItem(.separator())
            let h = NSMenuItem(title: "Show an answer", action: nil, keyEquivalent: "")
            h.isEnabled = false
            sub.addItem(h)
            for a in answer { sub.addItem(actionItem(a)) }
        }
        if app?.runner.canUndo == true {
            sub.addItem(.separator())
            sub.addItem(makeItem("Undo Last Rewrite", #selector(undoRewrite)))
        }
        parent.submenu = sub
        return parent
    }

    private func actionItem(_ a: TouchBarAction) -> NSMenuItem {
        let mi = makeItem(a.title, #selector(runAction(_:)))
        mi.representedObject = a.id
        if !a.symbol.isEmpty { mi.image = NSImage(systemSymbolName: a.symbol, accessibilityDescription: nil) }
        mi.isEnabled = app?.runner.isBusy != true
        return mi
    }

    private func touchBarMenu() -> NSMenuItem {
        let store = TouchBarStore.shared
        let parent = NSMenuItem(title: "Touch Bar", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let status = NSMenuItem(title: app?.touchBar?.statusLine ?? TouchBarSPI.statusLine, action: nil, keyEquivalent: "")
        status.isEnabled = false
        sub.addItem(status)
        sub.addItem(.separator())
        let flip = makeItem(app?.touchBar?.active == true ? "Switch to the Normal Bar  (or tap fn)" : "Switch to Proof's Bar  (or tap fn)",
                            #selector(switchTouchBar))
        flip.isEnabled = store.enabled
        sub.addItem(flip)
        sub.addItem(.separator())
        let on = makeItem("Show Proof's Touch Bar", #selector(toggleTouchBar))
        on.state = store.enabled ? .on : .off
        sub.addItem(on)
        let toggles: [(String, Bool, Selector)] = [
            ("Switch with fn Key", store.fnToggle, #selector(toggleFn)),
            ("App Controls", store.showAppControls, #selector(toggleAppControls)),
            ("Now Playing", store.showNowPlaying, #selector(toggleNowPlaying)),
            ("CPU, Memory, Battery", store.showStats, #selector(toggleStats)),
            ("Open AI Buttons While Typing", store.autoOpenWhileTyping, #selector(toggleAutoOpen)),
        ]
        for (title, state, action) in toggles {
            let mi = makeItem(title, action)
            mi.state = state ? .on : .off
            mi.isEnabled = store.enabled
            sub.addItem(mi)
        }
        sub.addItem(.separator())
        sub.addItem(makeItem("Edit Buttons…", #selector(openSettings)))
        parent.submenu = sub
        return parent
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        app?.runAction(id)
    }
    @objc private func undoRewrite() { app?.undoLastAction() }
    @objc private func lookAtScreen() { app?.lookAtScreen() }
    @objc private func toggleTouchBar() { TouchBarStore.shared.enabled.toggle() }
    @objc private func toggleAppControls() { TouchBarStore.shared.showAppControls.toggle() }
    @objc private func toggleNowPlaying() { TouchBarStore.shared.showNowPlaying.toggle() }
    @objc private func toggleStats() { TouchBarStore.shared.showStats.toggle() }
    @objc private func switchTouchBar() { app?.touchBar?.toggleActive() }
    @objc private func toggleFn() { TouchBarStore.shared.fnToggle.toggle() }
    @objc private func toggleAutoOpen() { TouchBarStore.shared.autoOpenWhileTyping.toggle() }

    private func makeItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
        mi.target = self
        return mi
    }

    @objc private func resume() { app?.resume() }
    @objc private func pause30() { app?.pause(for: 30 * 60) }
    @objc private func pause60() { app?.pause(for: 60 * 60) }
    @objc private func pauseTomorrow() { app?.pauseUntilTomorrow() }
    @objc private func toggleApp() { app?.toggleCurrentApp() }
    @objc private func toggleField() { app?.toggleCurrentField() }
    @objc private func checkSelection() { app?.checkSelection() }
    @objc private func openSuggestions() { app?.toggleSuggestions() }
    @objc private func openSettings() { app?.showSettings() }
    @objc private func openDebug() { app?.showDebug() }
    @objc private func openOnboarding() { app?.showOnboarding() }
    @objc private func quit() { NSApp.terminate(nil) }
}

/// Top of the menu bar menu, like a Control Center tile.
private struct MenuHeader: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var usage = UsageStore.shared
    let status: () -> String
    let toggle: () -> Void

    var body: some View {
        let on = settings.checkingEnabled
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(on ? Color.accentColor : Color.secondary.opacity(0.35))
                        .frame(width: 30, height: 30)
                    Image(systemName: on ? "checkmark.seal.fill" : "pause.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Proof").font(.system(size: 13, weight: .semibold))
                    Text(status()).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                Toggle("", isOn: Binding(get: { on }, set: { _ in toggle() }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            Text("Today \(Pricing.format(usage.today.cost)) · Month \(Pricing.format(usage.thisMonth.cost)) · Total \(Pricing.format(usage.allTimeCost))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: 300, alignment: .leading)
    }
}
