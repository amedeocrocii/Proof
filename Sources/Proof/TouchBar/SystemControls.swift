import AppKit
import ApplicationServices
import Carbon
import Darwin

/// The system half of Proof's Touch Bar: what Apple's expanded Control Strip does
/// (brightness, keyboard light, media, volume, screenshot, Focus, Mission Control).
@MainActor
enum SystemControls {
    /// Special keys, the same events the real F-row sends (NX_KEYTYPE_*).
    enum AuxKey: Int32 {
        case soundUp = 0, soundDown = 1, brightnessUp = 2, brightnessDown = 3, mute = 7
        case play = 16, next = 17, previous = 18, fast = 19, rewind = 20
        case illuminationUp = 21, illuminationDown = 22
    }

    static func press(_ key: AuxKey) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let state: Int32 = down ? 0xa : 0xb
            let data1 = Int((key.rawValue << 16) | (state << 8))
            guard let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags,
                                                 timestamp: 0, windowNumber: 0, context: nil,
                                                 subtype: 8, data1: data1, data2: -1) else { continue }
            event.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    // MARK: Display brightness (DisplayServices, works on Apple silicon; falls back to the key)

    private typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (UInt32, Float) -> Int32

    nonisolated(unsafe) private static let displayServices: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    nonisolated(unsafe) private static let getBrightnessFn: GetBrightness? = {
        guard let h = displayServices, let s = dlsym(h, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(s, to: GetBrightness.self)
    }()
    nonisolated(unsafe) private static let setBrightnessFn: SetBrightness? = {
        guard let h = displayServices, let s = dlsym(h, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(s, to: SetBrightness.self)
    }()

    /// Steps the built-in display by 1/16, like the real keys. Returns the new level (0...1).
    @discardableResult
    static func stepBrightness(up: Bool) -> Float? {
        let display = CGMainDisplayID()
        if let get = getBrightnessFn, let set = setBrightnessFn {
            var level: Float = 0
            if get(display, &level) == 0 {
                let new = min(1, max(0, level + (up ? 1 : -1) / 16))
                if set(display, new) == 0 { return new }
            }
        }
        press(up ? .brightnessUp : .brightnessDown)
        return nil
    }

    static func brightness() -> Float? {
        guard let get = getBrightnessFn else { return nil }
        var v: Float = 0
        return get(CGMainDisplayID(), &v) == 0 ? v : nil
    }

    static func setBrightness(_ v: Float) {
        _ = setBrightnessFn?(CGMainDisplayID(), min(1, max(0.02, v)))
    }

    // MARK: Volume (AppleScript's own volume commands, no permission needed)

    static func volume() -> Float? {
        guard let v = scriptValue("output volume of (get volume settings)")?.int32Value else { return nil }
        return Float(v) / 100
    }

    static func isMuted() -> Bool {
        scriptValue("output muted of (get volume settings)")?.booleanValue ?? false
    }

    static func setVolume(_ v: Float) {
        runScript("set volume output volume \(Int((v * 100).rounded())) without output muted")
    }

    // MARK: Keyboard backlight (CoreBrightness, falls back to the key)

    private typealias GetKB = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias SetKB = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool

    nonisolated(unsafe) private static let keyboardClient: NSObject? = {
        _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY)
        guard let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        return cls.init()
    }()

    /// The built-in keyboard's backlight ID, asked from CoreBrightness (1 if it won't say).
    private static let keyboardID: UInt64 = {
        let sel = NSSelectorFromString("copyKeyboardBacklightIDs")
        guard let client = keyboardClient, client.responds(to: sel),
              let ids = client.perform(sel)?.takeRetainedValue() as? [NSNumber],
              let first = ids.first else { return 1 }
        return first.uint64Value
    }()

    private static func keyboardFns() -> (NSObject, Selector, GetKB, Selector, SetKB)? {
        let getSel = NSSelectorFromString("brightnessForKeyboard:")
        let setSel = NSSelectorFromString("setBrightness:forKeyboard:")
        guard let client = keyboardClient, client.responds(to: getSel), client.responds(to: setSel),
              let getIMP = class_getMethodImplementation(type(of: client), getSel),
              let setIMP = class_getMethodImplementation(type(of: client), setSel) else { return nil }
        return (client, getSel, unsafeBitCast(getIMP, to: GetKB.self), setSel, unsafeBitCast(setIMP, to: SetKB.self))
    }

    static func keyboardLight() -> Float? {
        guard let k = keyboardFns() else { return nil }
        return k.2(k.0, k.1, keyboardID)
    }

    @discardableResult
    static func setKeyboardLight(_ v: Float) -> Bool {
        guard let k = keyboardFns() else { return false }
        return k.4(k.0, k.3, min(1, max(0, v)), keyboardID)
    }

    @discardableResult
    static func stepKeyboardLight(up: Bool) -> Float? {
        if let level = keyboardLight() {
            let new = min(1, max(0, level + (up ? 1 : -1) / 16))
            if setKeyboardLight(new) { return new }
        }
        press(up ? .illuminationUp : .illuminationDown)
        return nil
    }

    // MARK: Apps and Focus

    static func openMissionControl() {
        openApp("/System/Applications/Mission Control.app")
    }

    static func openScreenshot() {
        openApp("/System/Applications/Utilities/Screenshot.app")
    }

    /// Sleeps the display, which locks the Mac when a password is required after sleep.
    static func lock() {
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["displaysleepnow"]
            try? p.run()
        }
    }

    static func openActivityMonitor() {
        openApp("/System/Applications/Utilities/Activity Monitor.app")
    }

    private static func openApp(_ path: String) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config)
    }

    /// macOS has no public switch for Do Not Disturb. Proof runs your Shortcut named
    /// "Proof Focus" (Set Focus → Do Not Disturb → Toggle). Without it, opens Focus settings.
    static func toggleFocus() {
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            p.arguments = ["run", "Proof Focus"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            var ok = false
            do {
                try p.run()
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            } catch {}
            if !ok {
                await MainActor.run {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Focus-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    // MARK: Keys to the front app

    static func sendKeys(_ code: Int, _ flags: CGEventFlags) {
        let src = CGEventSource(stateID: .combinedSessionState)
        var f = flags
        if [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow].contains(code) {
            f.insert(.maskSecondaryFn)
            f.insert(.maskNumericPad)
        }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: down)
            e?.flags = f
            e?.post(tap: .cghidEventTap)
        }
    }

    /// Clicks a menu item of the front app through Accessibility, e.g. ["History", "Back"].
    /// Works whatever the keyboard layout. False if the item isn't there.
    static func pressMenu(_ path: [String], pid: pid_t) -> Bool {
        guard !path.isEmpty, var current = AXElement.application(pid: pid).element(kAXMenuBarAttribute) else { return false }
        for (i, title) in path.enumerated() {
            guard let children = current.rawValue(kAXChildrenAttribute) as? [AXUIElement] else { return false }
            guard let item = children.map(AXElement.init).first(where: { $0.string(kAXTitleAttribute) == title }) else { return false }
            if i == path.count - 1 {
                guard item.bool(kAXEnabledAttribute) != false else { return false }
                return AXUIElementPerformAction(item.ref, kAXPressAction as CFString) == .success
            }
            guard let menu = (item.rawValue(kAXChildrenAttribute) as? [AXUIElement])?.first else { return false }
            current = AXElement(menu)
        }
        return false
    }

    /// AppleScript to a running app (Spotify, Music). macOS asks once for permission.
    @discardableResult
    static func runScript(_ source: String) -> String? {
        scriptValue(source)?.stringValue
    }

    static func scriptValue(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil ? result : nil
    }
}

// MARK: - Per-app controls

/// One button in the app section of the Touch Bar.
struct AppControl {
    enum Action {
        case keys(Int, CGEventFlags)
        case menu([String], fallback: (Int, CGEventFlags)?)
        case script(String)
    }
    let title: String
    let symbol: String
    let action: Action
}

/// Buttons for the app in front. Letter shortcuts only (they sit in the same place on the
/// Italian and the US keyboard); everything else goes through the app's own menus.
@MainActor
enum AppControls {
    private static let cmd: CGEventFlags = .maskCommand
    private static let shift: CGEventFlags = .maskShift
    private static let ctrl: CGEventFlags = .maskControl
    private static let opt: CGEventFlags = .maskAlternate

    static let browsers: Set<String> = [
        "com.google.Chrome", "com.apple.Safari", "com.brave.Browser", "company.thebrowser.Browser",
        "com.microsoft.edgemac", "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    /// Built-in buttons (unless you switched them off) plus the ones you added in Settings.
    /// For apps Proof has no buttons for: the shortcuts nearly every Mac app understands.
    static let basics: [AppControl] = [
        AppControl(title: "New", symbol: "plus", action: .keys(kVK_ANSI_N, .maskCommand)),
        AppControl(title: "Find", symbol: "magnifyingglass", action: .keys(kVK_ANSI_F, .maskCommand)),
        AppControl(title: "Undo", symbol: "arrow.uturn.backward", action: .keys(kVK_ANSI_Z, .maskCommand)),
        AppControl(title: "Redo", symbol: "arrow.uturn.forward", action: .keys(kVK_ANSI_Z, [.maskCommand, .maskShift])),
        AppControl(title: "Close", symbol: "xmark", action: .keys(kVK_ANSI_W, .maskCommand)),
        AppControl(title: "Hide", symbol: "eye.slash", action: .keys(kVK_ANSI_H, .maskCommand)),
    ]

    static func controls(for bundleID: String?) -> [AppControl] {
        guard let id = bundleID else { return [] }
        let store = TouchBarStore.shared
        var list = store.hiddenBuiltIns.contains(id) ? [] : builtIn(for: id)
        list += store.customButtons.filter { $0.bundleID == id }.map {
            AppControl(title: $0.title.isEmpty ? "Button" : $0.title,
                       symbol: $0.symbol.isEmpty ? "command" : $0.symbol,
                       action: .keys(Int($0.shortcut.keyCode), flags($0.shortcut.modifiers)))
        }
        return list
    }

    /// Carbon modifier bits (as stored by the shortcut recorder) → event flags.
    static func flags(_ carbon: UInt32) -> CGEventFlags {
        var f: CGEventFlags = []
        if carbon & UInt32(cmdKey) != 0 { f.insert(.maskCommand) }
        if carbon & UInt32(shiftKey) != 0 { f.insert(.maskShift) }
        if carbon & UInt32(optionKey) != 0 { f.insert(.maskAlternate) }
        if carbon & UInt32(controlKey) != 0 { f.insert(.maskControl) }
        return f
    }

    static func builtIn(for id: String) -> [AppControl] {
        if browsers.contains(id) { return browser }
        switch id {
        case "com.spotify.client": return player("Spotify", shuffle: "set shuffling to not shuffling", repeatCmd: "set repeating to not repeating")
        case "com.apple.Music": return player("Music", shuffle: "set shuffle enabled to not shuffle enabled", repeatCmd: "if song repeat is off then\nset song repeat to all\nelse\nset song repeat to off\nend if")
        case "com.apple.finder": return finder
        case "us.zoom.xos": return zoom
        case "com.microsoft.Excel": return excel
        case "com.microsoft.Powerpoint": return powerpoint
        case "com.microsoft.Word": return word
        case "md.obsidian": return obsidian
        case "notion.id": return notion
        case "com.apple.mail": return mail
        case "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable": return terminal
        case "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed": return editor
        case "com.apple.dt.Xcode": return xcode
        case "com.apple.Preview": return preview
        default: return []
        }
    }

    static func perform(_ c: AppControl) {
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        switch c.action {
        case .keys(let code, let flags):
            SystemControls.sendKeys(code, flags)
        case .menu(let path, let fallback):
            if let pid, SystemControls.pressMenu(path, pid: pid) { return }
            if let fb = fallback { SystemControls.sendKeys(fb.0, fb.1) }
        case .script(let s):
            SystemControls.runScript(s)
        }
    }

    // MARK: Sets

    private static let browser: [AppControl] = [
        .init(title: "Back", symbol: "chevron.left", action: .menu(["History", "Back"], fallback: (kVK_LeftArrow, cmd))),
        .init(title: "Forward", symbol: "chevron.right", action: .menu(["History", "Forward"], fallback: (kVK_RightArrow, cmd))),
        .init(title: "Reload", symbol: "arrow.clockwise", action: .keys(kVK_ANSI_R, cmd)),
        .init(title: "Previous tab", symbol: "arrow.left.square", action: .keys(kVK_Tab, [ctrl, shift])),
        .init(title: "Next tab", symbol: "arrow.right.square", action: .keys(kVK_Tab, ctrl)),
        .init(title: "New tab", symbol: "plus.square", action: .keys(kVK_ANSI_T, cmd)),
        .init(title: "Close tab", symbol: "xmark.square", action: .keys(kVK_ANSI_W, cmd)),
        .init(title: "Reopen tab", symbol: "arrow.uturn.backward.square", action: .keys(kVK_ANSI_T, [cmd, shift])),
    ]

    private static func player(_ app: String, shuffle: String, repeatCmd: String) -> [AppControl] {
        [
            .init(title: "Shuffle", symbol: "shuffle", action: .script("tell application \"\(app)\" to \(shuffle)")),
            .init(title: "Repeat", symbol: "repeat", action: .script("tell application \"\(app)\"\n\(repeatCmd)\nend tell")),
            .init(title: "Restart", symbol: "backward.end.fill", action: .script("tell application \"\(app)\" to set player position to 0")),
        ]
    }

    private static let finder: [AppControl] = [
        .init(title: "Back", symbol: "chevron.left", action: .menu(["Go", "Back"], fallback: nil)),
        .init(title: "Up", symbol: "arrow.up", action: .keys(kVK_UpArrow, cmd)),
        .init(title: "New folder", symbol: "folder.badge.plus", action: .keys(kVK_ANSI_N, [cmd, shift])),
        .init(title: "Quick Look", symbol: "eye", action: .keys(kVK_Space, [])),
        .init(title: "Get Info", symbol: "info.circle", action: .keys(kVK_ANSI_I, cmd)),
        .init(title: "Downloads", symbol: "arrow.down.circle", action: .keys(kVK_ANSI_L, [cmd, opt])),
    ]

    private static let zoom: [AppControl] = [
        .init(title: "Mute", symbol: "mic.slash.fill", action: .keys(kVK_ANSI_A, [cmd, shift])),
        .init(title: "Video", symbol: "video.slash.fill", action: .keys(kVK_ANSI_V, [cmd, shift])),
        .init(title: "Share", symbol: "rectangle.on.rectangle", action: .keys(kVK_ANSI_S, [cmd, shift])),
        .init(title: "Chat", symbol: "bubble.left.and.bubble.right", action: .keys(kVK_ANSI_H, [cmd, shift])),
        .init(title: "Raise hand", symbol: "hand.raised.fill", action: .keys(kVK_ANSI_Y, opt)),
    ]

    private static let excel: [AppControl] = [
        .init(title: "AutoSum", symbol: "sum", action: .keys(kVK_ANSI_T, [cmd, shift])),
        .init(title: "$ ref", symbol: "dollarsign.square", action: .keys(kVK_ANSI_T, cmd)),
        .init(title: "Fill down", symbol: "arrow.down.to.line", action: .keys(kVK_ANSI_D, ctrl)),
        .init(title: "Fill right", symbol: "arrow.right.to.line", action: .keys(kVK_ANSI_R, ctrl)),
        .init(title: "Filter", symbol: "line.3.horizontal.decrease.circle", action: .keys(kVK_ANSI_F, [cmd, shift])),
        .init(title: "Function", symbol: "function", action: .keys(kVK_F3, shift)),
        .init(title: "Format", symbol: "tablecells", action: .keys(kVK_ANSI_1, cmd)),
    ]

    private static let powerpoint: [AppControl] = [
        .init(title: "Present", symbol: "play.rectangle.fill", action: .keys(kVK_Return, [cmd, shift])),
        .init(title: "New slide", symbol: "plus.rectangle.on.rectangle", action: .keys(kVK_ANSI_N, [cmd, shift])),
        .init(title: "Duplicate", symbol: "square.on.square", action: .keys(kVK_ANSI_D, cmd)),
    ]

    private static let word: [AppControl] = [
        .init(title: "Bold", symbol: "bold", action: .keys(kVK_ANSI_B, cmd)),
        .init(title: "Italic", symbol: "italic", action: .keys(kVK_ANSI_I, cmd)),
        .init(title: "Underline", symbol: "underline", action: .keys(kVK_ANSI_U, cmd)),
        .init(title: "Comment", symbol: "text.bubble", action: .keys(kVK_ANSI_A, [cmd, opt])),
    ]

    private static let obsidian: [AppControl] = [
        .init(title: "Switcher", symbol: "magnifyingglass", action: .keys(kVK_ANSI_O, cmd)),
        .init(title: "Commands", symbol: "command", action: .keys(kVK_ANSI_P, cmd)),
        .init(title: "New note", symbol: "square.and.pencil", action: .keys(kVK_ANSI_N, cmd)),
        .init(title: "Graph", symbol: "point.3.connected.trianglepath.dotted", action: .keys(kVK_ANSI_G, cmd)),
        .init(title: "Back", symbol: "chevron.left", action: .keys(kVK_LeftArrow, [cmd, opt])),
    ]

    private static let notion: [AppControl] = [
        .init(title: "Search", symbol: "magnifyingglass", action: .keys(kVK_ANSI_P, cmd)),
        .init(title: "New page", symbol: "square.and.pencil", action: .keys(kVK_ANSI_N, cmd)),
        .init(title: "Comment", symbol: "text.bubble", action: .keys(kVK_ANSI_M, [cmd, shift])),
        .init(title: "Back", symbol: "chevron.left", action: .menu(["History", "Back"], fallback: nil)),
    ]

    private static let mail: [AppControl] = [
        .init(title: "New", symbol: "square.and.pencil", action: .keys(kVK_ANSI_N, cmd)),
        .init(title: "Reply", symbol: "arrowshape.turn.up.left", action: .keys(kVK_ANSI_R, cmd)),
        .init(title: "Reply all", symbol: "arrowshape.turn.up.left.2", action: .keys(kVK_ANSI_R, [cmd, shift])),
        .init(title: "Forward", symbol: "arrowshape.turn.up.right", action: .keys(kVK_ANSI_F, [cmd, shift])),
        .init(title: "Archive", symbol: "archivebox", action: .keys(kVK_ANSI_A, [cmd, ctrl])),
    ]

    private static let terminal: [AppControl] = [
        .init(title: "Stop", symbol: "stop.fill", action: .keys(kVK_ANSI_C, ctrl)),
        .init(title: "Clear", symbol: "clear", action: .keys(kVK_ANSI_K, cmd)),
        .init(title: "New tab", symbol: "plus.square", action: .keys(kVK_ANSI_T, cmd)),
        .init(title: "Close", symbol: "xmark.square", action: .keys(kVK_ANSI_W, cmd)),
    ]

    private static let editor: [AppControl] = [
        .init(title: "Commands", symbol: "command", action: .keys(kVK_ANSI_P, [cmd, shift])),
        .init(title: "Open file", symbol: "doc.text.magnifyingglass", action: .keys(kVK_ANSI_P, cmd)),
        .init(title: "Sidebar", symbol: "sidebar.left", action: .keys(kVK_ANSI_B, cmd)),
        .init(title: "Search all", symbol: "magnifyingglass", action: .keys(kVK_ANSI_F, [cmd, shift])),
        .init(title: "Format", symbol: "text.alignleft", action: .keys(kVK_ANSI_F, [shift, opt])),
    ]

    private static let xcode: [AppControl] = [
        .init(title: "Run", symbol: "play.fill", action: .keys(kVK_ANSI_R, cmd)),
        .init(title: "Build", symbol: "hammer.fill", action: .keys(kVK_ANSI_B, cmd)),
        .init(title: "Stop", symbol: "stop.fill", action: .menu(["Product", "Stop"], fallback: nil)),
        .init(title: "Open quickly", symbol: "magnifyingglass", action: .keys(kVK_ANSI_O, [cmd, shift])),
    ]

    private static let preview: [AppControl] = [
        .init(title: "Highlight", symbol: "highlighter", action: .keys(kVK_ANSI_H, [cmd, ctrl])),
        .init(title: "Rotate", symbol: "rotate.right", action: .keys(kVK_ANSI_R, cmd)),
        .init(title: "Markup", symbol: "pencil.tip.crop.circle", action: .keys(kVK_ANSI_A, [cmd, shift])),
    ]
}
