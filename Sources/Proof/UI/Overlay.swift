import AppKit
import ApplicationServices
import Combine
import QuartzCore
import SwiftUI

/// Grammarly-style layer over the focused field:
/// - underlines drawn in a transparent, click-through panel,
/// - a card that pops up when you hover or click an underline,
/// - a small badge with the number of open suggestions (also the fallback for apps
///   that don't report where their text is on screen).
@MainActor
final class OverlayController {
    private let engine: CheckEngine
    private let openList: () -> Void

    private let underlinePanel: NSPanel
    private let underlineView = UnderlineView()
    private let badgePanel: NSPanel
    private let badgeModel = BadgeModel()
    private let cardPanel: NSPanel
    private let cardModel: CardModel
    private let cardHost: FirstMouseHostingView<CardView>

    private struct Placed {
        let suggestion: Suggestion
        let rects: [CGRect]           // AppKit screen coordinates
    }
    private var placed: [Placed] = []
    private var cardSuggestionID: String?
    private var cardAnchor: CGRect = .zero

    private var mouseMonitor: Any?
    private var layoutWork: DispatchWorkItem?
    private var hoverWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private var keyTap: CFMachPort?
    private var keyTapSource: CFRunLoopSource?
    private var subscriptions = Set<AnyCancellable>()

    init(engine: CheckEngine, openList: @escaping () -> Void) {
        self.engine = engine
        self.openList = openList
        underlinePanel = Self.makePanel(clickThrough: true)
        badgePanel = Self.makePanel(clickThrough: false)
        cardPanel = Self.makePanel(clickThrough: false)
        let model = CardModel()
        cardModel = model
        cardHost = FirstMouseHostingView(rootView: CardView(model: model))

        // All stored properties are set; configure the panels.
        underlinePanel.contentView = underlineView
        cardPanel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        cardPanel.hasShadow = true
        cardPanel.contentView = cardHost
        badgePanel.contentView = FirstMouseHostingView(rootView: BadgeView(model: badgeModel))

        badgeModel.onClick = { [weak self] in self?.openList() }
        cardModel.onAccept = { [weak self] in self?.acceptCard() }
        cardModel.onDismiss = { [weak self] in self?.dismissCard() }
        cardModel.onIgnore = { [weak self] in self?.ignoreCard() }
        cardModel.onHoverChange = { [weak self] inside in
            if inside { self?.hideWork?.cancel() } else { self?.scheduleHideCard() }
        }

        // Hide when another app (or Proof's own Settings) comes to the front.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleLayout(delay: 0.05) }
        }
        // Caret moves, window moves/resizes: re-place underlines (the card follows its
        // suggestion; clicking an underline moves the caret, so don't close the card here).
        engine.onGeometryChange = { [weak self] in
            self?.scheduleLayout(delay: 0.03)
        }
        engine.$suggestions
            .sink { [weak self] _ in self?.scheduleLayout(delay: 0.01) }
            .store(in: &subscriptions)
        engine.$status
            .sink { [weak self] _ in self?.scheduleLayout(delay: 0.01) }
            .store(in: &subscriptions)
    }

    private static func makePanel(clickThrough: Bool) -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.isFloatingPanel = true
        p.level = .floating
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = clickThrough
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return p
    }

    // MARK: Animation

    private func fadeIn(_ panel: NSPanel, duration: Double = 0.16) {
        if panel.isVisible, panel.alphaValue > 0.99 { panel.orderFrontRegardless(); return }
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func fadeOut(_ panel: NSPanel, duration: Double = 0.12) {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            panel.animator().alphaValue = 0
        }, completionHandler: {
            // Only hide if nothing faded it back in meanwhile.
            if panel.alphaValue < 0.01 { panel.orderOut(nil) }
        })
    }

    // MARK: Layout

    func scheduleLayout(delay: Double) {
        layoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.layout() }
        }
        layoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func layout() {
        guard let el = engine.checkedElement, let pid = el.pid,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let visible = Self.visibleFrame(of: el) else {
            hideAll()
            return
        }

        // Underlines
        var newPlaced: [Placed] = []
        for s in engine.suggestions {
            let rects = Self.rects(for: s, in: el).filter { visible.insetBy(dx: -2, dy: -2).intersects($0) }
            if !rects.isEmpty { newPlaced.append(Placed(suggestion: s, rects: rects)) }
        }
        placed = newPlaced

        if placed.isEmpty {
            fadeOut(underlinePanel)
        } else {
            let frame = visible.insetBy(dx: -4, dy: -6)
            underlinePanel.setFrame(frame, display: false)
            underlineView.items = placed.flatMap { p in
                p.rects.map { UnderlineView.Item(id: p.suggestion.id,
                                                 rect: $0.offsetBy(dx: -frame.minX, dy: -frame.minY),
                                                 color: NSColor(p.suggestion.category.color)) }
            }
            underlineView.highlightedID = cardSuggestionID
            underlineView.needsDisplay = true
            fadeIn(underlinePanel, duration: 0.22)
        }

        // Card follows its suggestion, or closes if the suggestion is gone.
        if let id = cardSuggestionID {
            if let p = placed.first(where: { $0.suggestion.id == id }), let first = p.rects.first {
                cardAnchor = first
                positionCard()
            } else if !engine.suggestions.contains(where: { $0.id == id }) {
                hideCard()
            }
        }

        layoutBadge(visible: visible)
        updateMouseMonitor()
    }

    private func layoutBadge(visible: CGRect) {
        switch engine.status {
        case .off, .idle:
            fadeOut(badgePanel)
            return
        default: break
        }
        badgeModel.count = engine.suggestions.count
        badgeModel.hasCorrectness = engine.suggestions.contains { $0.category == .correctness }
        badgeModel.checking = engine.status == .checking
        if case .error = engine.status { badgeModel.error = true } else { badgeModel.error = false }

        let size = CGSize(width: 30, height: 20)
        let origin: CGPoint
        if visible.height < 44 {
            // Single-line field: sit just outside its right edge.
            origin = CGPoint(x: visible.maxX + 4, y: visible.midY - size.height / 2)
        } else {
            origin = CGPoint(x: visible.maxX - size.width - 6, y: visible.minY + 6)
        }
        badgePanel.setFrame(CGRect(origin: origin, size: size), display: true)
        fadeIn(badgePanel)
    }

    private func hideAll() {
        fadeOut(underlinePanel)
        fadeOut(badgePanel)
        hideCard()
        placed = []
        updateMouseMonitor()
    }

    // MARK: Geometry

    /// The part of the field you can actually see: clipped to its scroll area and window.
    static func visibleFrame(of el: AXElement) -> CGRect? {
        guard var frame = el.axFrame else { return nil }
        var parent = el.element(kAXParentAttribute)
        var depth = 0
        while let p = parent, depth < 5 {
            if p.string(kAXRoleAttribute) == kAXScrollAreaRole, let f = p.axFrame {
                frame = frame.intersection(f)
                break
            }
            parent = p.element(kAXParentAttribute)
            depth += 1
        }
        if let window = el.element(kAXWindowAttribute), let wf = window.axFrame {
            frame = frame.intersection(wf)
        }
        guard !frame.isNull, frame.width > 4, frame.height > 4 else { return nil }
        return ScreenGeometry.appKitRect(fromAX: frame)
    }

    /// One rect per visual line of the flagged text, in AppKit screen coordinates.
    static func rects(for s: Suggestion, in el: AXElement) -> [CGRect] {
        let r = s.range
        guard r.length > 0,
              let whole = el.bounds(for: CFRange(location: r.location, length: r.length)),
              sane(whole) else { return [] }
        let firstChar = el.bounds(for: CFRange(location: r.location, length: 1))
        let lineHeight = firstChar.map { $0.height } ?? whole.height
        if whole.height <= lineHeight * 1.5 {
            return [ScreenGeometry.appKitRect(fromAX: whole)]
        }
        // Spans several lines: measure word by word and merge words on the same line.
        var lines: [CGRect] = []
        let ns = s.original as NSString
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: .byWords) { _, wr, _, _ in
            guard let b = el.bounds(for: CFRange(location: r.location + wr.location, length: wr.length)),
                  sane(b) else { return }
            if let i = lines.firstIndex(where: { abs($0.midY - b.midY) < lineHeight / 2 }) {
                lines[i] = lines[i].union(b)
            } else {
                lines.append(b)
            }
        }
        return lines.map(ScreenGeometry.appKitRect(fromAX:))
    }

    private static func sane(_ r: CGRect) -> Bool {
        r.width > 0 && r.height >= 4 && r.height < 400 && !(r.origin.x == 0 && r.origin.y == 0)
    }

    // MARK: Mouse

    /// Only watch the mouse while underlines are on screen (no cost otherwise).
    private func updateMouseMonitor() {
        if placed.isEmpty {
            if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
            return
        }
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .scrollWheel]) { [weak self] event in
            let type = event.type
            let point = NSEvent.mouseLocation
            MainActor.assumeIsolated { self?.mouse(type: type, at: point) }
        }
    }

    private func mouse(type: NSEvent.EventType, at point: CGPoint) {
        if type == .scrollWheel {
            hideCard()
            scheduleLayout(delay: 0.05)
            return
        }
        let hit = placed.first { p in p.rects.contains { $0.insetBy(dx: -1, dy: -4).contains(point) } }
        if let hit {
            hideWork?.cancel()
            if cardSuggestionID == hit.suggestion.id { return }
            hoverWork?.cancel()
            if type == .leftMouseDown {
                showCard(for: hit)
            } else {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated { self?.showCard(for: hit) }
                }
                hoverWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            }
        } else {
            hoverWork?.cancel()
            if cardSuggestionID != nil, !cardPanel.frame.insetBy(dx: -6, dy: -6).contains(point) {
                scheduleHideCard()
            }
        }
    }

    // MARK: Card

    private func showCard(for p: Placed) {
        cardSuggestionID = p.suggestion.id
        cardModel.suggestion = p.suggestion
        cardAnchor = p.rects.first ?? .zero
        underlineView.highlightedID = p.suggestion.id
        underlineView.needsDisplay = true
        positionCard()
        fadeIn(cardPanel, duration: 0.14)
        installKeyTap()
    }

    private func positionCard() {
        cardHost.layoutSubtreeIfNeeded()
        let size = cardHost.fittingSize
        let screen = NSScreen.screens.first { $0.frame.intersects(cardAnchor) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? .zero
        var origin = CGPoint(x: cardAnchor.minX - 8, y: cardAnchor.minY - size.height - 6)   // below
        if origin.y < screen.minY { origin.y = cardAnchor.maxY + 6 }                          // or above
        origin.x = min(max(origin.x, screen.minX + 4), screen.maxX - size.width - 4)
        cardPanel.setFrame(CGRect(origin: origin, size: size), display: true)
    }

    private func scheduleHideCard() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.hideCard() }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func hideCard() {
        hoverWork?.cancel()
        hideWork?.cancel()
        guard cardSuggestionID != nil else { return }
        cardSuggestionID = nil
        fadeOut(cardPanel, duration: 0.1)
        cardModel.suggestion = nil
        removeKeyTap()
        underlineView.highlightedID = nil
        underlineView.needsDisplay = true
    }

    private func acceptCard() {
        guard let s = cardModel.suggestion else { return }
        hideCard()
        Task { await engine.accept(s) }
    }

    private func dismissCard() {
        guard let s = cardModel.suggestion else { return }
        hideCard()
        engine.dismiss(s)
    }

    private func ignoreCard() {
        guard let s = cardModel.suggestion else { return }
        hideCard()
        engine.alwaysIgnore(s)
    }

    // MARK: Tab / Esc, only while the card is open

    fileprivate func handleKey(_ keyCode: Int64) -> Bool {
        guard cardSuggestionID != nil else { return false }
        switch keyCode {
        case 48: acceptCard(); return true     // Tab
        case 53: dismissCard(); return true    // Esc
        default: return false
        }
    }

    fileprivate func reenableKeyTap() {
        if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
    }

    private func installKeyTap() {
        guard keyTap == nil else { return }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: proofKeyTapCallback, userInfo: refcon) else { return }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        keyTap = tap
        keyTapSource = source
    }

    private func removeKeyTap() {
        if let tap = keyTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = keyTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        keyTap = nil
        keyTapSource = nil
    }
}

/// Swallows plain Tab / Esc while a card is open; everything else passes through.
/// Key codes are physical positions, identical on the Italian and US layouts.
private func proofKeyTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                 refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<OverlayController>.fromOpaque(refcon).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        MainActor.assumeIsolated { controller.reenableKeyTap() }
        return Unmanaged.passUnretained(event)
    }
    guard type == .keyDown else { return Unmanaged.passUnretained(event) }
    let modifiers = event.flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
    guard modifiers.isEmpty else { return Unmanaged.passUnretained(event) }
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    guard code == 48 || code == 53 else { return Unmanaged.passUnretained(event) }
    let handled = MainActor.assumeIsolated { controller.handleKey(code) }
    return handled ? nil : Unmanaged.passUnretained(event)
}

// MARK: - Underline drawing

final class UnderlineView: NSView {
    struct Item {
        let id: String
        let rect: CGRect
        let color: NSColor
    }
    var items: [Item] = []
    var highlightedID: String?

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        for item in items {
            if item.id == highlightedID {
                item.color.withAlphaComponent(0.16).setFill()
                NSBezierPath(roundedRect: item.rect.insetBy(dx: -1, dy: 0), xRadius: 2, yRadius: 2).fill()
            }
            let y = item.rect.minY + 1
            let path = NSBezierPath()
            path.move(to: CGPoint(x: item.rect.minX, y: y))
            path.line(to: CGPoint(x: item.rect.maxX, y: y))
            path.lineWidth = 2
            path.lineCapStyle = .round
            item.color.withAlphaComponent(0.9).setStroke()
            path.stroke()
        }
    }
}

// MARK: - Card

@MainActor
final class CardModel: ObservableObject {
    @Published var suggestion: Suggestion?
    var onAccept: () -> Void = {}
    var onDismiss: () -> Void = {}
    var onIgnore: () -> Void = {}
    var onHoverChange: (Bool) -> Void = { _ in }
}

struct CardView: View {
    @ObservedObject var model: CardModel
    @ObservedObject var usage = UsageStore.shared

    var body: some View {
        Group {
            if let s = model.suggestion {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Circle().fill(s.category.color).frame(width: 7, height: 7)
                        Text(s.category.rawValue.capitalized)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(s.category.color)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(s.original)
                            .strikethrough(true, color: s.category.color)
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                        Text(s.replacement.isEmpty ? "(remove)" : s.replacement).bold()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    if !s.reason.isEmpty {
                        Text(s.reason)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 6) {
                        Button("Accept") { model.onAccept() }
                            .buttonStyle(.borderedProminent)
                            .tint(s.category.color)
                        Button("Dismiss") { model.onDismiss() }
                        Button("Always ignore") { model.onIgnore() }
                    }
                    .controlSize(.small)
                    HStack {
                        Text("Tab accepts · Esc dismisses")
                        Spacer(minLength: 8)
                        Text(usage.shortLine).monospacedDigit()
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
                .padding(12)
                .frame(minWidth: 240, maxWidth: 340, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.regularMaterial)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
                )
                .onHover { model.onHoverChange($0) }
                .id(s.id)
                .transition(.asymmetric(
                    insertion: .scale(scale: 0.94, anchor: .top).combined(with: .opacity),
                    removal: .opacity))
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: model.suggestion?.id)
    }
}

// MARK: - Badge

@MainActor
final class BadgeModel: ObservableObject {
    @Published var count = 0
    @Published var hasCorrectness = false
    @Published var checking = false
    @Published var error = false
    var onClick: () -> Void = {}
}

struct BadgeView: View {
    @ObservedObject var model: BadgeModel

    var body: some View {
        Button(action: { model.onClick() }) {
            ZStack {
                Capsule().fill(fill)
                if model.error {
                    Image(systemName: "exclamationmark").font(.system(size: 10, weight: .bold))
                } else if model.count > 0 {
                    Text("\(model.count)").font(.system(size: 11, weight: .bold)).monospacedDigit()
                        .contentTransition(.numericText())
                } else if model.checking {
                    Image(systemName: "ellipsis").font(.system(size: 11, weight: .bold))
                        .symbolEffect(.pulse)
                } else {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 30, height: 20)
            .scaleEffect(model.count > 0 ? 1 : 0.92)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: model.count)
            .animation(.easeInOut(duration: 0.2), value: model.checking)
        }
        .buttonStyle(.plain)
        .help("Proof: click to see all suggestions")
    }

    private var fill: Color {
        if model.error { return .orange }
        if model.count == 0 { return Color.green.opacity(0.85) }
        return model.hasCorrectness ? IssueCategory.correctness.color : IssueCategory.clarity.color
    }
}
