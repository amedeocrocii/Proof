import AppKit
import ApplicationServices
import Carbon

/// Follows the focused text field across apps using AXObserver notifications.
/// No polling: work only happens when macOS tells us focus or text changed.
@MainActor
final class FocusTracker: ObservableObject {
    @Published private(set) var snapshot: FieldSnapshot?
    @Published private(set) var probes: [String: AppProbe] = [:]
    @Published private(set) var isRunning = false

    enum FieldEvent { case focusChanged, valueChanged, geometryChanged }
    /// The check engine listens here.
    var onFieldEvent: ((FieldEvent) -> Void)?

    var currentBundleID: String? { currentApp?.bundleIdentifier }
    var currentAppName: String? { currentApp?.localizedName }

    /// The focused element, or nil for password fields and while secure input is on.
    var readableFocusedElement: AXElement? {
        guard let el = focusedElement, !el.isSecureTextField, !IsSecureEventInputEnabled() else { return nil }
        return el
    }

    var focusedIsSecure: Bool {
        guard let el = focusedElement else { return false }
        return el.isSecureTextField || IsSecureEventInputEnabled()
    }

    /// The debug window turns this on to show the text.
    var readsText = false
    static let maxDisplayedCharacters = 20_000

    private var observers: [pid_t: AXObserver] = [:]
    private var currentApp: NSRunningApplication?
    private var focusedElement: AXElement?
    private var focusedElementPID: pid_t?
    private var pendingRefresh: DispatchWorkItem?
    private var workspaceTokens: [NSObjectProtocol] = []
    private var enablerResults: [pid_t: String] = [:]
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let messagingTimeout: Float = 0.25

    // MARK: Lifecycle

    func start() {
        guard !isRunning else { return }
        isRunning = true
        AXElement.systemWide.setTimeout(messagingTimeout)

        let nc = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appActivated(app) }
        })
        workspaceTokens.append(nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated { if let pid { self?.removeObserver(pid: pid) } }
        })

        appActivated(NSWorkspace.shared.frontmostApplication)
    }

    func stop() {
        workspaceTokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceTokens.removeAll()
        detachFromFocusedElement()
        for pid in Array(observers.keys) { removeObserver(pid: pid) }
        currentApp = nil
        snapshot = nil
        isRunning = false
    }

    // MARK: App switching

    private func appActivated(_ app: NSRunningApplication?) {
        // Ignore Proof itself, so clicking the debug window keeps showing your last field.
        guard let app, app.processIdentifier != ownPID else { return }
        currentApp = app
        let pid = app.processIdentifier
        let appElement = AXElement.application(pid: pid)
        appElement.setTimeout(messagingTimeout)

        let needsDelayedRequery = enableAccessibilityIfNeeded(app, appElement)
        ensureObserver(pid: pid, appElement: appElement)
        focusChanged(to: appElement.element(kAXFocusedUIElementAttribute))

        if needsDelayedRequery {
            // Chromium/Electron build their accessibility tree lazily after being asked.
            // One delayed re-query (not polling) picks up the field once the tree exists.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.currentApp?.processIdentifier == pid else { return }
                    self.focusChanged(to: appElement.element(kAXFocusedUIElementAttribute))
                }
            }
        }
    }

    /// Chrome and Electron apps hide their text from Accessibility until asked.
    /// Returns true if we just turned it on.
    private func enableAccessibilityIfNeeded(_ app: NSRunningApplication, _ appElement: AXElement) -> Bool {
        let pid = app.processIdentifier
        guard enablerResults[pid] == nil else { return false }
        let kind = AppKind.detect(app)
        guard kind != .native else { enablerResults[pid] = "not needed"; return false }

        // AXManualAccessibility is the lighter switch (no side effects on window
        // animations). Fall back to AXEnhancedUserInterface only if it is refused.
        let manual = appElement.set("AXManualAccessibility", kCFBooleanTrue)
        if manual == .success {
            enablerResults[pid] = "AXManualAccessibility on"
        } else {
            let enhanced = appElement.set("AXEnhancedUserInterface", kCFBooleanTrue)
            enablerResults[pid] = enhanced == .success
                ? "AXEnhancedUserInterface on"
                : "failed (manual \(manual.rawValue), enhanced \(enhanced.rawValue))"
        }
        return true
    }

    private func ensureObserver(pid: pid_t, appElement: AXElement) {
        guard observers[pid] == nil else { return }
        var created: AXObserver?
        guard AXObserverCreate(pid, proofAXCallback, &created) == .success, let observer = created else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXFocusedUIElementChangedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification] {
            AXObserverAddNotification(observer, appElement.ref, n as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    private func removeObserver(pid: pid_t) {
        if focusedElementPID == pid { detachFromFocusedElement() }
        if let observer = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        enablerResults[pid] = nil
    }

    // MARK: Notifications

    fileprivate func handle(notification: String, element: AXElement) {
        switch notification {
        case kAXFocusedUIElementChangedNotification:
            // Re-query the app rather than trusting the payload; some apps send the app element.
            if let pid = element.pid {
                let focused = AXElement.application(pid: pid).element(kAXFocusedUIElementAttribute)
                focusChanged(to: focused ?? element)
            } else {
                focusChanged(to: element)
            }
        case kAXValueChangedNotification:
            scheduleRefresh()
            onFieldEvent?(.valueChanged)
        case kAXSelectedTextChangedNotification:
            scheduleRefresh()
            onFieldEvent?(.geometryChanged)
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            onFieldEvent?(.geometryChanged)
        case kAXUIElementDestroyedNotification:
            if element == focusedElement {
                detachFromFocusedElement()
                refresh()
                onFieldEvent?(.focusChanged)
            }
        default:
            break
        }
    }

    private static let elementNotifications = [
        kAXValueChangedNotification,
        kAXSelectedTextChangedNotification,
        kAXUIElementDestroyedNotification,
    ]

    private func focusChanged(to newElement: AXElement?) {
        if newElement == focusedElement, newElement != nil { scheduleRefresh(); return }
        detachFromFocusedElement()
        focusedElement = newElement

        // Never subscribe to changes in a password field.
        if let el = newElement, !el.isSecureTextField, let pid = el.pid, let observer = observers[pid] {
            el.setTimeout(messagingTimeout)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            for n in Self.elementNotifications {
                AXObserverAddNotification(observer, el.ref, n as CFString, refcon)
            }
            focusedElementPID = pid
        }
        refresh()
        onFieldEvent?(.focusChanged)
    }

    private func detachFromFocusedElement() {
        if let el = focusedElement, let pid = focusedElementPID, let observer = observers[pid] {
            for n in Self.elementNotifications {
                AXObserverRemoveNotification(observer, el.ref, n as CFString)
            }
        }
        focusedElement = nil
        focusedElementPID = nil
    }

    /// Coalesce bursts of keystrokes into one read.
    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    // MARK: Snapshot

    func refresh() {
        guard let app = currentApp else { snapshot = nil; return }
        let pid = app.processIdentifier
        var s = FieldSnapshot(
            appName: app.localizedName ?? "Unknown",
            bundleID: app.bundleIdentifier ?? "pid \(pid)",
            pid: pid,
            appKind: AppKind.detect(app),
            accessibilityEnabler: enablerResults[pid])

        guard let el = focusedElement else {
            publish(s)
            return
        }
        s.hasFocusedElement = true
        s.role = el.string(kAXRoleAttribute)
        s.subrole = el.string(kAXSubroleAttribute)
        s.roleDescription = el.string(kAXRoleDescriptionAttribute)

        // Password check comes before ANY read of the content.
        if el.isSecureTextField {
            s.isSecure = true
            s.secureReason = "Password field"
            publish(s)
            return
        }
        if IsSecureEventInputEnabled() {
            s.isSecure = true
            s.secureReason = "Secure input is on (some app is protecting a password entry)"
            publish(s)
            return
        }

        let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField"]
        s.valueSettable = el.isSettable(kAXValueAttribute)
        s.selectedTextSettable = el.isSettable(kAXSelectedTextAttribute)
        s.selectedRangeSettable = el.isSettable(kAXSelectedTextRangeAttribute)
        s.selectedRange = el.range(kAXSelectedTextRangeAttribute)

        if let value = el.string(kAXValueAttribute) {
            s.canReadValue = true
            let ns = value as NSString
            s.characterCount = ns.length
            if readsText {
                if ns.length > Self.maxDisplayedCharacters {
                    s.text = ns.substring(to: Self.maxDisplayedCharacters)
                    s.textTruncated = true
                } else {
                    s.text = value
                }
            }
        } else {
            s.characterCount = el.int(kAXNumberOfCharactersAttribute)
        }
        s.isTextLike = textRoles.contains(s.role ?? "")
            || (s.canReadValue && (s.valueSettable || s.selectedTextSettable))

        s.supportsBoundsForRange = el.parameterizedAttributeNames
            .contains(kAXBoundsForRangeParameterizedAttribute)
        if s.supportsBoundsForRange, let probe = Self.probeRange(selection: s.selectedRange, count: s.characterCount) {
            s.probeRange = probe
            if let rect = el.bounds(for: probe), rect.width > 0 || rect.height > 0 {
                s.boundsAX = rect
                let appKit = ScreenGeometry.appKitRect(fromAX: rect)
                s.boundsAppKit = appKit
                s.boundsScreen = ScreenGeometry.screenName(for: appKit)
            }
        }
        publish(s)
    }

    /// Use the selection if there is one, otherwise the character just before the caret.
    private static func probeRange(selection: CFRange?, count: Int?) -> CFRange? {
        if let sel = selection, sel.length > 0 { return sel }
        guard let count, count > 0 else { return nil }
        let caret = selection?.location ?? count
        let start = max(0, min(caret - 1, count - 1))
        return CFRange(location: start, length: 1)
    }

    private func publish(_ s: FieldSnapshot) {
        snapshot = s
        var probe = probes[s.bundleID] ?? AppProbe(bundleID: s.bundleID, appName: s.appName, kind: s.appKind)
        probe.lastSeen = Date()
        probe.enabler = s.accessibilityEnabler ?? "-"
        if s.hasFocusedElement {
            probe.sawFocus = true
            probe.lastRole = [s.role, s.subrole].compactMap { $0 }.joined(separator: " / ")
            if s.isSecure {
                probe.secureFieldsSkipped += 1
            } else if s.isTextLike {
                probe.canRead = s.canReadValue
                probe.canWriteValue = s.valueSettable
                probe.canWriteSelection = s.selectedRangeSettable && s.selectedTextSettable
                probe.hasBounds = s.boundsAX != nil
            }
        }
        probes[s.bundleID] = probe
    }

    /// Plain-text table for pasting into a chat. Never includes your text.
    func capabilityReport() -> String {
        var lines = ["Proof capability report (\(Date().formatted()))",
                     "App | Kind | Enabler | Role | Read | Write sel | Write value | Bounds | Verdict"]
        for p in probes.values.sorted(by: { $0.appName < $1.appName }) {
            func yn(_ b: Bool) -> String { b ? "yes" : "no" }
            lines.append([p.appName, p.kind.rawValue, p.enabler, p.lastRole, yn(p.canRead),
                          yn(p.canWriteSelection), yn(p.canWriteValue), yn(p.hasBounds), p.verdict]
                .joined(separator: " | "))
        }
        return lines.joined(separator: "\n")
    }
}

/// C callback for AXObserver. Runs on the main run loop.
private func proofAXCallback(_ observer: AXObserver, _ element: AXUIElement,
                             _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    let tracker = Unmanaged<FocusTracker>.fromOpaque(refcon).takeUnretainedValue()
    let name = notification as String
    let el = AXElement(element)
    MainActor.assumeIsolated {
        tracker.handle(notification: name, element: el)
    }
}
