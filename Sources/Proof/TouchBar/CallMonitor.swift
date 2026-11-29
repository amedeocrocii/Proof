import AppKit
import ApplicationServices
import Carbon

/// Notices when you're in a Zoom, Google Meet or Teams call, and drives the call buttons.
///
/// Zoom: its "Meeting" menu only exists during a meeting, and that menu says "Unmute Audio" /
/// "Start Video" when you're muted / off camera, so the mic and camera buttons show the real state.
/// Meet and Teams: found by window title; their mic and camera states are tracked from your taps.
@MainActor
final class CallMonitor: ObservableObject {
    enum App: String {
        case zoom = "Zoom", meet = "Meet", teams = "Teams"
    }

    @Published private(set) var app: App?
    @Published private(set) var since: Date?
    @Published private(set) var micOff = false
    @Published private(set) var camOff = false

    private var pid: pid_t?
    private var timer: Timer?

    private static let browsers = ["com.google.Chrome", "com.brave.Browser", "company.thebrowser.Browser",
                                   "com.microsoft.edgemac", "com.apple.Safari", "com.vivaldi.Vivaldi"]

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poll()
    }

    var inCall: Bool { app != nil }

    /// When the call was last seen. Meet and Teams are found by window title, and the title goes away
    /// while you look at another tab or window, so they get a longer grace period than Zoom.
    private var lastSeen = Date.distantPast

    func poll() {
        guard Permissions.isTrusted else { return }
        let found = detect()
        let now = Date()
        if let found {
            lastSeen = now
            if found.0 != app {
                app = found.0
                since = now
                micOff = false
                camOff = false
            }
            pid = found.1
        } else if let current = app {
            let grace: TimeInterval = current == .zoom ? 5 : 90
            if now.timeIntervalSince(lastSeen) > grace || !isRunning(pid) {
                app = nil
                pid = nil
                since = nil
                micOff = false
                camOff = false
            }
        }
        if app == .zoom, let pid { readZoomState(pid) }
    }

    private func isRunning(_ pid: pid_t?) -> Bool {
        guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isTerminated
    }

    private static func isMeetTitle(_ t: String) -> Bool {
        t.hasPrefix("Meet - ") || t.hasPrefix("Meet – ") || t.contains("meet.google.com")
    }

    /// Teams' main window has titles like "Chat | Microsoft Teams"; a call window has the meeting's name.
    private static func isTeamsCallTitle(_ t: String) -> Bool {
        let tabs = ["Chat", "Activity", "Calendar", "Calls", "Teams", "Files", "Apps", "Copilot", "OneDrive", "Communities", "Microsoft Teams"]
        if tabs.contains(where: { t.hasPrefix($0 + " |") || t == $0 }) { return false }
        return t.localizedCaseInsensitiveContains("meeting") || t.localizedCaseInsensitiveContains("call with")
            || t.localizedCaseInsensitiveContains("| call") || t.localizedCaseInsensitiveContains("compact view")
    }

    private func detect() -> (App, pid_t)? {
        let running = NSWorkspace.shared.runningApplications
        if let zoom = running.first(where: { $0.bundleIdentifier == "us.zoom.xos" }),
           Self.menuTitles(zoom.processIdentifier).contains("Meeting") {
            return (.zoom, zoom.processIdentifier)
        }
        for b in running where Self.browsers.contains(b.bundleIdentifier ?? "") {
            if Self.windowTitles(b.processIdentifier).contains(where: Self.isMeetTitle) {
                return (.meet, b.processIdentifier)
            }
        }
        if let teams = running.first(where: { ["com.microsoft.teams2", "com.microsoft.teams"].contains($0.bundleIdentifier ?? "") }),
           Self.windowTitles(teams.processIdentifier).contains(where: Self.isTeamsCallTitle) {
            return (.teams, teams.processIdentifier)
        }
        return nil
    }

    private func readZoomState(_ pid: pid_t) {
        let items = Self.menuItemTitles(pid, menu: "Meeting")
        if items.contains("Unmute Audio") { micOff = true } else if items.contains("Mute Audio") { micOff = false }
        if items.contains("Start Video") { camOff = true } else if items.contains("Stop Video") { camOff = false }
    }

    // MARK: Actions

    func toggleMic() {
        guard let app, let pid else { return }
        switch app {
        case .zoom:
            if !SystemControls.pressMenu(["Meeting", micOff ? "Unmute Audio" : "Mute Audio"], pid: pid) {
                keys(pid, kVK_ANSI_A, [.maskCommand, .maskShift])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in MainActor.assumeIsolated { self?.poll() } }
        case .meet:
            keys(pid, kVK_ANSI_D, .maskCommand)
            micOff.toggle()
        case .teams:
            keys(pid, kVK_ANSI_M, [.maskCommand, .maskShift])
            micOff.toggle()
        }
    }

    func toggleCamera() {
        guard let app, let pid else { return }
        switch app {
        case .zoom:
            if !SystemControls.pressMenu(["Meeting", camOff ? "Start Video" : "Stop Video"], pid: pid) {
                keys(pid, kVK_ANSI_V, [.maskCommand, .maskShift])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in MainActor.assumeIsolated { self?.poll() } }
        case .meet:
            keys(pid, kVK_ANSI_E, .maskCommand)
            camOff.toggle()
        case .teams:
            keys(pid, kVK_ANSI_O, [.maskCommand, .maskShift])
            camOff.toggle()
        }
    }

    func share() {
        guard let app, let pid else { return }
        switch app {
        case .zoom: keys(pid, kVK_ANSI_S, [.maskCommand, .maskShift])
        case .teams: keys(pid, kVK_ANSI_E, [.maskCommand, .maskShift])
        case .meet: focusCallWindow()
        }
    }

    func chat() {
        guard let app, let pid else { return }
        switch app {
        case .zoom: keys(pid, kVK_ANSI_H, [.maskCommand, .maskShift])
        case .teams: keys(pid, kVK_ANSI_R, [.maskCommand, .maskShift])
        case .meet: keys(pid, kVK_ANSI_C, [.maskCommand, .maskControl])
        }
    }

    func raiseHand() {
        guard let app, let pid else { return }
        switch app {
        case .zoom: keys(pid, kVK_ANSI_Y, .maskAlternate)
        case .teams: keys(pid, kVK_ANSI_K, [.maskCommand, .maskShift])
        case .meet: keys(pid, kVK_ANSI_H, [.maskCommand, .maskControl])
        }
    }

    /// Zoom and Teams ask before leaving; Meet closes the tab.
    func leave() {
        guard let app, let pid else { return }
        switch app {
        case .zoom: keys(pid, kVK_ANSI_W, .maskCommand)
        case .teams: keys(pid, kVK_ANSI_H, [.maskCommand, .maskShift])
        case .meet: keys(pid, kVK_ANSI_W, .maskCommand)
        }
    }

    /// Brings the call's own window forward (the Meet window, not whatever tab is in front).
    /// False for Meet when its window can't be found, so a shortcut never lands on another tab.
    @discardableResult
    func focusCallWindow() -> Bool {
        guard let app, let pid else { return false }
        bringToFront(pid)
        guard app == .meet else { return true }
        let el = AXElement.application(pid: pid)
        el.setTimeout(0.2)
        let windows = (el.rawValue(kAXWindowsAttribute) as? [AXUIElement])?.map(AXElement.init) ?? []
        guard let meet = windows.first(where: { Self.isMeetTitle($0.string(kAXTitleAttribute) ?? "") }) else { return false }
        AXUIElementPerformAction(meet.ref, kAXRaiseAction as CFString)
        el.set(kAXFocusedWindowAttribute, meet.ref)
        return true
    }

    func bringToFront(_ pid: pid_t) {
        NSRunningApplication(processIdentifier: pid)?.activate()
    }

    /// Call shortcuts only work in the call's window, so bring it forward first. For Meet the front
    /// window's title is checked again right before the keys go out: Cmd-W or Cmd-D must never hit another tab.
    private func keys(_ pid: pid_t, _ code: Int, _ flags: CGEventFlags) {
        let app = self.app
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if front, app != .meet || meetIsFront(pid) {
            SystemControls.sendKeys(code, flags)
            return
        }
        guard focusCallWindow() else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if app == .meet, !self.meetIsFront(pid) { return }
                SystemControls.sendKeys(code, flags)
            }
        }
    }

    private func meetIsFront(_ pid: pid_t) -> Bool {
        let el = AXElement.application(pid: pid)
        el.setTimeout(0.2)
        return el.element(kAXFocusedWindowAttribute)?.string(kAXTitleAttribute).map(Self.isMeetTitle) ?? false
    }

    // MARK: Accessibility helpers

    private static func children(_ el: AXElement) -> [AXElement] {
        (el.rawValue(kAXChildrenAttribute) as? [AXUIElement])?.map(AXElement.init) ?? []
    }

    static func menuTitles(_ pid: pid_t) -> [String] {
        let app = AXElement.application(pid: pid)
        app.setTimeout(0.2)
        guard let bar = app.element(kAXMenuBarAttribute) else { return [] }
        return children(bar).compactMap { $0.string(kAXTitleAttribute) }
    }

    static func menuItemTitles(_ pid: pid_t, menu: String) -> [String] {
        let app = AXElement.application(pid: pid)
        app.setTimeout(0.2)
        guard let bar = app.element(kAXMenuBarAttribute),
              let top = children(bar).first(where: { $0.string(kAXTitleAttribute) == menu }),
              let sub = children(top).first else { return [] }
        return children(sub).compactMap { $0.string(kAXTitleAttribute) }
    }

    static func windowTitles(_ pid: pid_t) -> [String] {
        let app = AXElement.application(pid: pid)
        app.setTimeout(0.2)
        let windows = (app.rawValue(kAXWindowsAttribute) as? [AXUIElement])?.map(AXElement.init) ?? []
        return windows.compactMap { $0.string(kAXTitleAttribute) }
    }
}
