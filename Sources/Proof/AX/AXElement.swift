import AppKit
import ApplicationServices

/// Thin, typed wrapper around AXUIElement. Every call is synchronous and
/// bounded by the messaging timeout set on the element (see FocusTracker).
struct AXElement: Hashable {
    let ref: AXUIElement

    init(_ ref: AXUIElement) { self.ref = ref }

    static let systemWide = AXElement(AXUIElementCreateSystemWide())

    static func application(pid: pid_t) -> AXElement {
        AXElement(AXUIElementCreateApplication(pid))
    }

    static func == (lhs: AXElement, rhs: AXElement) -> Bool { CFEqual(lhs.ref, rhs.ref) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(ref)) }

    // MARK: Reading

    func rawValue(_ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(ref, attribute as CFString, &value)
        return err == .success ? value : nil
    }

    func string(_ attribute: String) -> String? { rawValue(attribute) as? String }
    func bool(_ attribute: String) -> Bool? { rawValue(attribute) as? Bool }
    func int(_ attribute: String) -> Int? { rawValue(attribute) as? Int }

    func element(_ attribute: String) -> AXElement? {
        guard let v = rawValue(attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXElement(unsafeBitCast(v, to: AXUIElement.self))
    }

    func range(_ attribute: String) -> CFRange? {
        guard let v = rawValue(attribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(unsafeBitCast(v, to: AXValue.self), .cfRange, &r) ? r : nil
    }

    func isSettable(_ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(ref, attribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    var attributeNames: [String] {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(ref, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    var parameterizedAttributeNames: [String] {
        var names: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(ref, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    func point(_ attribute: String) -> CGPoint? {
        guard let v = rawValue(attribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(unsafeBitCast(v, to: AXValue.self), .cgPoint, &p) ? p : nil
    }

    func size(_ attribute: String) -> CGSize? {
        guard let v = rawValue(attribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(unsafeBitCast(v, to: AXValue.self), .cgSize, &s) ? s : nil
    }

    /// Element frame in Accessibility (top-left origin) coordinates.
    var axFrame: CGRect? {
        guard let p = point(kAXPositionAttribute), let s = size(kAXSizeAttribute),
              s.width > 0, s.height > 0 else { return nil }
        return CGRect(origin: p, size: s)
    }

    var pid: pid_t? {
        var p: pid_t = 0
        return AXUIElementGetPid(ref, &p) == .success ? p : nil
    }

    /// Screen rectangle of a character range, in Accessibility coordinates
    /// (origin at the TOP-left of the primary display). Use ScreenGeometry to convert.
    func bounds(for range: CFRange) -> CGRect? {
        var r = range
        guard let param = AXValueCreate(.cfRange, &r) else { return nil }
        var out: CFTypeRef?
        let err = AXUIElementCopyParameterizedAttributeValue(
            ref, kAXBoundsForRangeParameterizedAttribute as CFString, param, &out)
        guard err == .success, let out, CFGetTypeID(out) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(unsafeBitCast(out, to: AXValue.self), .cgRect, &rect) else { return nil }
        return rect
    }

    // MARK: Writing

    @discardableResult
    func set(_ attribute: String, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(ref, attribute as CFString, value)
    }

    func setTimeout(_ seconds: Float) {
        AXUIElementSetMessagingTimeout(ref, seconds)
    }

    // MARK: Safety

    /// True for password fields. Checked BEFORE any read of the value.
    var isSecureTextField: Bool {
        let role = string(kAXRoleAttribute)
        let subrole = string(kAXSubroleAttribute)
        return subrole == kAXSecureTextFieldSubrole
            || role == "AXSecureTextField"
            || subrole == "AXSecureTextField"
    }
}

enum ScreenGeometry {
    /// Accessibility uses a top-left origin on the primary display; AppKit uses
    /// bottom-left. Both share the same global space across every display, so a
    /// single flip against the primary display's height is correct for external
    /// monitors too (including ones placed above or to the left of the laptop).
    static func appKitRect(fromAX r: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero })
                ?? NSScreen.screens.first else { return r }
        let h = primary.frame.height
        return CGRect(x: r.origin.x, y: h - r.origin.y - r.height, width: r.width, height: r.height)
    }

    static func screenName(for appKitRect: CGRect) -> String {
        let center = CGPoint(x: appKitRect.midX, y: appKitRect.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) }
        return screen?.localizedName ?? "off-screen"
    }
}
