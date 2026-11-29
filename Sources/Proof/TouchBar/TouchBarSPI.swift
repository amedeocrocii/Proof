import AppKit
import Darwin

/// Bridge to the private Touch Bar calls that MTMR, Pock and BetterTouchTool use to show
/// a bar from a background app (over every app) and to put a button in the Control Strip.
///
/// Nothing here is linked at build time. Every function and selector is looked up at run
/// time and checked before it is called, so if a macOS update removes one, Proof keeps
/// running and the menu says what's missing instead of crashing.
@MainActor
enum TouchBarSPI {
    // MARK: DFRFoundation (C functions)

    nonisolated(unsafe) private static let dfr: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY)

    private typealias SetPresenceFn = @convention(c) (CFString, Bool) -> Void
    private typealias CloseBoxFn = @convention(c) (Bool) -> Void

    nonisolated(unsafe) private static let setPresenceFn: SetPresenceFn? = {
        guard let dfr, let sym = dlsym(dfr, "DFRElementSetControlStripPresenceForIdentifier") else { return nil }
        return unsafeBitCast(sym, to: SetPresenceFn.self)
    }()

    nonisolated(unsafe) private static let closeBoxFn: CloseBoxFn? = {
        guard let dfr, let sym = dlsym(dfr, "DFRSystemModalShowsCloseBoxWhenFrontMost") else { return nil }
        return unsafeBitCast(sym, to: CloseBoxFn.self)
    }()

    // MARK: NSTouchBar / NSTouchBarItem class methods (Objective-C)

    private typealias OneArg = @convention(c) (AnyObject, Selector, AnyObject) -> Void
    private typealias TwoArgs = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> Void
    private typealias Placement = @convention(c) (AnyObject, Selector, AnyObject, Int64, AnyObject) -> Void

    private struct Found: @unchecked Sendable {
        let sel: Selector
        let imp: IMP
    }

    nonisolated private static func classIMP(_ cls: AnyClass, _ name: String) -> Found? {
        let sel = NSSelectorFromString(name)
        guard let method = class_getClassMethod(cls, sel) else { return nil }
        return Found(sel: sel, imp: method_getImplementation(method))
    }

    private static let presentWithPlacement = classIMP(NSTouchBar.self, "presentSystemModalTouchBar:placement:systemTrayItemIdentifier:")
    private static let presentModern = classIMP(NSTouchBar.self, "presentSystemModalTouchBar:systemTrayItemIdentifier:")
    private static let presentLegacy = classIMP(NSTouchBar.self, "presentSystemModalFunctionBar:systemTrayItemIdentifier:")
    private static let minimizeModern = classIMP(NSTouchBar.self, "minimizeSystemModalTouchBar:")
    private static let minimizeLegacy = classIMP(NSTouchBar.self, "minimizeSystemModalFunctionBar:")
    private static let dismissModern = classIMP(NSTouchBar.self, "dismissSystemModalTouchBar:")
    private static let dismissLegacy = classIMP(NSTouchBar.self, "dismissSystemModalFunctionBar:")
    private static let addTray = classIMP(NSTouchBarItem.self, "addSystemTrayItem:")
    private static let removeTray = classIMP(NSTouchBarItem.self, "removeSystemTrayItem:")

    // MARK: Status

    static var canPresent: Bool { presentWithPlacement != nil || presentModern != nil || presentLegacy != nil }
    static var canUseControlStrip: Bool { addTray != nil && setPresenceFn != nil }

    /// One line for the menu and Settings.
    static var statusLine: String {
        if dfr == nil { return "Touch Bar framework not found (this Mac may have no Touch Bar)" }
        if !canPresent { return "This macOS no longer allows apps to show a Touch Bar over other apps" }
        if !canUseControlStrip { return "Ready (no Control Strip button on this macOS)" }
        return "Ready"
    }

    /// Every check, for Settings → Touch Bar.
    static var diagnostics: [(String, Bool)] {
        [("DFRFoundation framework", dfr != nil),
         ("Show bar over other apps", canPresent),
         ("Full-width placement", presentWithPlacement != nil),
         ("Hide bar", minimizeModern != nil || minimizeLegacy != nil),
         ("Control Strip button", addTray != nil),
         ("Control Strip presence", setPresenceFn != nil),
         ("Close box", closeBoxFn != nil)]
    }

    // MARK: Calls

    /// Shows `bar` over whatever app is in front. `fullWidth` hides the Control Strip.
    static func present(_ bar: NSTouchBar, trayID: String, fullWidth: Bool) {
        let cls = NSTouchBar.self as AnyObject
        let id = trayID as NSString
        if let f = presentWithPlacement {
            unsafeBitCast(f.imp, to: Placement.self)(cls, f.sel, bar, fullWidth ? 1 : 0, id)
        } else if let f = presentModern {
            unsafeBitCast(f.imp, to: TwoArgs.self)(cls, f.sel, bar, id)
        } else if let f = presentLegacy {
            unsafeBitCast(f.imp, to: TwoArgs.self)(cls, f.sel, bar, id)
        }
    }

    /// Gives the Touch Bar back to the front app; Proof's Control Strip button stays.
    static func minimize(_ bar: NSTouchBar) {
        let cls = NSTouchBar.self as AnyObject
        if let f = minimizeModern ?? minimizeLegacy {
            unsafeBitCast(f.imp, to: OneArg.self)(cls, f.sel, bar)
        } else {
            dismiss(bar)        // older/newer macOS without minimize: take the bar down instead
        }
    }

    static func dismiss(_ bar: NSTouchBar) {
        let cls = NSTouchBar.self as AnyObject
        if let f = dismissModern ?? dismissLegacy {
            unsafeBitCast(f.imp, to: OneArg.self)(cls, f.sel, bar)
        }
    }

    /// The small Proof button on the right of the Touch Bar, next to volume and brightness.
    static func addControlStripItem(_ item: NSTouchBarItem) {
        guard let f = addTray else { return }
        unsafeBitCast(f.imp, to: OneArg.self)(NSTouchBarItem.self as AnyObject, f.sel, item)
        setPresenceFn?(item.identifier.rawValue as CFString, true)
    }

    static func removeControlStripItem(_ item: NSTouchBarItem) {
        setPresenceFn?(item.identifier.rawValue as CFString, false)
        guard let f = removeTray else { return }
        unsafeBitCast(f.imp, to: OneArg.self)(NSTouchBarItem.self as AnyObject, f.sel, item)
    }

    /// The ✕ on the left of Proof's bar, which hands the bar back to the front app.
    static func showCloseBox(_ on: Bool) {
        closeBoxFn?(on)
    }
}
