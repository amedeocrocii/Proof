import AppKit
import ApplicationServices
import Carbon

enum ReplaceOutcome {
    case accessibility
    case clipboard
    case failed(String)
}

/// Replaces one range of text in another app's field.
/// 1. Accessibility: select the range, write the new text into the selection.
/// 2. Fallback: select the range, put the replacement on the clipboard, press Cmd+V,
///    then put the previous clipboard contents back.
/// Every step is verified by re-reading the field, because some apps (Electron
/// especially) report success without changing anything.
@MainActor
enum TextReplacer {
    static func replace(range: NSRange, original: String, replacement: String,
                        in el: AXElement) async -> ReplaceOutcome {
        guard !el.isSecureTextField, !IsSecureEventInputEnabled() else { return .failed("password field") }
        guard let before = el.string(kAXValueAttribute) else { return .failed("can't read the field") }

        // The text may have moved since the check. Re-find the original nearby.
        guard let target = resolve(range: range, original: original, in: before) else {
            return .failed("the text changed; wait for the next check")
        }
        let expected = (before as NSString).replacingCharacters(in: target, with: replacement)

        // 1. Accessibility write
        if select(target, in: el) {
            let err = el.set(kAXSelectedTextAttribute, replacement as CFString)
            if err == .success {
                if await waitFor(el, expected: expected, at: target, replacement: replacement, timeout: 0.25) {
                    return .accessibility
                }
                // Something changed, but not into what we expected: stop, don't paste on top.
                if let now = el.string(kAXValueAttribute), now != before {
                    return .failed("the app changed the text unexpectedly; check it and press Cmd+Z if needed")
                }
            }
        }

        // 2. Clipboard fallback. Cmd+V goes to the frontmost app, so it must be the field's app.
        guard let pid = el.pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            return .failed("click back into the app first")
        }
        guard select(target, in: el) else { return .failed("this app doesn't let Proof select text") }

        let snapshot = PasteboardSnapshot.take()
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(replacement, forType: .string)
        // Ask clipboard managers not to record this temporary content.
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.writeObjects([item])
        let ourChangeCount = pb.changeCount

        postCommandV()
        let landed = await waitFor(el, expected: expected, at: target, replacement: replacement, timeout: 0.8)

        // Restore the user's clipboard, unless they copied something new in the meantime.
        try? await Task.sleep(nanoseconds: 250_000_000)
        if pb.changeCount == ourChangeCount { snapshot.restore() }

        return landed ? .clipboard : .failed("the paste didn't land in this field")
    }

    /// Exact range still holds the original? Otherwise the closest occurrence.
    private static func resolve(range: NSRange, original: String, in text: String) -> NSRange? {
        let ns = text as NSString
        if NSMaxRange(range) <= ns.length, ns.substring(with: range) == original { return range }
        var best: NSRange?
        var search = NSRange(location: 0, length: ns.length)
        while search.length > 0 {
            let r = ns.range(of: original, options: .literal, range: search)
            if r.location == NSNotFound { break }
            if best == nil || abs(r.location - range.location) < abs(best!.location - range.location) { best = r }
            let next = r.location + max(r.length, 1)
            search = NSRange(location: next, length: ns.length - next)
        }
        return best
    }

    private static func select(_ r: NSRange, in el: AXElement) -> Bool {
        var cf = CFRange(location: r.location, length: r.length)
        guard let value = AXValueCreate(.cfRange, &cf) else { return false }
        guard el.set(kAXSelectedTextRangeAttribute, value) == .success else { return false }
        if let now = el.range(kAXSelectedTextRangeAttribute) {
            return now.location == r.location && now.length == r.length
        }
        return true
    }

    /// Short, bounded wait for the app to apply the change (only runs during an accept).
    private static func waitFor(_ el: AXElement, expected: String, at r: NSRange,
                                replacement: String, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let now = el.string(kAXValueAttribute) {
                if now == expected { return true }
                // Some apps normalise whitespace elsewhere; accept if the edited spot matches.
                let ns = now as NSString
                let check = NSRange(location: r.location, length: (replacement as NSString).length)
                if (now as NSString).length == (expected as NSString).length,
                   NSMaxRange(check) <= ns.length, ns.substring(with: check) == replacement { return true }
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        } while Date() < deadline
        return false
    }

    private static func postCommandV() { postCommand(kVK_ANSI_V) }

    /// Presses Cmd + a key. Key codes are physical positions; C and V sit in the same
    /// place on the Italian and US layouts.
    static func postCommand(_ key: Int) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let code = CGKeyCode(key)
        let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

/// Copy of every item and type on the clipboard, held in memory only.
struct PasteboardSnapshot {
    let items: [[(NSPasteboard.PasteboardType, Data)]]

    static func take() -> PasteboardSnapshot {
        let items = NSPasteboard.general.pasteboardItems?.map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        } ?? []
        return PasteboardSnapshot(items: items)
    }

    func restore() {
        let pb = NSPasteboard.general
        pb.clearContents()
        let restored: [NSPasteboardItem] = items.map { pairs in
            let item = NSPasteboardItem()
            for (type, data) in pairs { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { pb.writeObjects(restored) }
    }
}
