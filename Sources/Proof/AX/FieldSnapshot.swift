import AppKit

/// What Proof can see about the focused text field right now. Lives in memory only.
struct FieldSnapshot {
    var appName: String
    var bundleID: String
    var pid: pid_t
    var appKind: AppKind
    var accessibilityEnabler: String?

    var hasFocusedElement = false
    var role: String?
    var subrole: String?
    var roleDescription: String?
    var isTextLike = false

    var isSecure = false
    var secureReason: String?

    var canReadValue = false
    var characterCount: Int?
    var text: String?            // nil for secure fields or when unreadable
    var textTruncated = false

    var valueSettable = false
    var selectedTextSettable = false
    var selectedRangeSettable = false
    var selectedRange: CFRange?

    var supportsBoundsForRange = false
    var probeRange: CFRange?
    var boundsAX: CGRect?
    var boundsAppKit: CGRect?
    var boundsScreen: String?

    var updatedAt = Date()
}

enum AppKind: String {
    case native = "Native"
    case electron = "Electron"
    case chromium = "Chromium browser"

    static let chromiumBundleIDs: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "com.google.Chrome.beta",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.chromium.Chromium",
    ]

    static func detect(_ app: NSRunningApplication) -> AppKind {
        if let id = app.bundleIdentifier, chromiumBundleIDs.contains(id) { return .chromium }
        if let url = app.bundleURL {
            let electron = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            if FileManager.default.fileExists(atPath: electron.path) { return .electron }
        }
        return .native
    }
}

/// Per-app capability record for the debug window. Contains no text.
struct AppProbe: Identifiable {
    var id: String { bundleID }
    var bundleID: String
    var appName: String
    var kind: AppKind
    var enabler: String = "-"
    var sawFocus = false
    var lastRole = "-"
    var canRead = false
    var canWriteValue = false
    var canWriteSelection = false
    var hasBounds = false
    var secureFieldsSkipped = 0
    var lastSeen = Date()

    var verdict: String {
        if !sawFocus { return "No focused element" }
        if canRead && hasBounds && (canWriteSelection || canWriteValue) { return "Full support" }
        if canRead && (canWriteSelection || canWriteValue) { return "No positions (list only)" }
        if canRead { return "Read only (clipboard fallback)" }
        return "Can't read (hotkey fallback)"
    }
}
