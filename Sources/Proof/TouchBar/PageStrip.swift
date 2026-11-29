import AppKit

/// The tab strip on the left of every Proof page: one colored icon per page.
/// Tap an icon to jump there, or swipe across the strip to go to the next / previous page.
final class PageStrip: NSView {
    struct Tab: Equatable {
        let page: ProofTouchBar.Page
        let symbol: String
        let color: NSColor
    }

    static let tabWidth: CGFloat = 30

    var tabs: [Tab] = [] {
        didSet {
            guard tabs != oldValue else { return }
            widthConstraint?.constant = Self.width(for: tabs.count)
            needsDisplay = true
        }
    }
    var current: ProofTouchBar.Page = .home {
        didSet { if current != oldValue { needsDisplay = true } }
    }
    var onSelect: ((ProofTouchBar.Page) -> Void)?

    private var startX: CGFloat?
    private var widthConstraint: NSLayoutConstraint?
    private var iconCache: [String: NSImage] = [:]

    static func width(for count: Int) -> CGFloat { CGFloat(count) * tabWidth + 8 }

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowedTouchTypes = [.direct]
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        let w = widthAnchor.constraint(equalToConstant: Self.width(for: 7))
        w.isActive = true
        widthConstraint = w
        heightAnchor.constraint(equalToConstant: 30).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(0.07).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8).fill()
        for (i, tab) in tabs.enumerated() {
            let r = NSRect(x: 4 + CGFloat(i) * Self.tabWidth, y: 2, width: Self.tabWidth, height: bounds.height - 4)
            let on = tab.page == current
            if on {
                tab.color.withAlphaComponent(0.9).setFill()
                NSBezierPath(roundedRect: r.insetBy(dx: 2, dy: 1), xRadius: 6, yRadius: 6).fill()
            }
            let img = icon(tab.symbol, on ? .white : tab.color)
            let s = img.size
            img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height))
        }
    }

    private func icon(_ symbol: String, _ color: NSColor) -> NSImage {
        let key = "\(symbol)|\(color.description)"
        if let hit = iconCache[key] { return hit }
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return NSImage()
        }
        let tinted = NSImage(size: base.size, flipped: false) { r in
            base.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        iconCache[key] = tinted
        return tinted
    }

    // MARK: Touch

    override func touchesBegan(with event: NSEvent) {
        startX = event.touches(matching: .began, in: self).first?.location(in: self).x
    }

    override func touchesEnded(with event: NSEvent) {
        defer { startX = nil }
        guard let t = event.touches(matching: .ended, in: self).first else { return }
        let x = t.location(in: self).x
        if let s = startX, abs(x - s) > 26 {
            step(x < s ? 1 : -1)          // swipe left = next page, like a phone
            return
        }
        let i = Int((x - 4) / Self.tabWidth)
        if tabs.indices.contains(i) { onSelect?(tabs[i].page) }
    }

    override func touchesCancelled(with event: NSEvent) { startX = nil }

    private func step(_ d: Int) {
        guard let i = tabs.firstIndex(where: { $0.page == current }) else { return }
        let j = max(0, min(tabs.count - 1, i + d))
        if j != i { onSelect?(tabs[j].page) }
    }
}
