import AppKit
import Combine
import SwiftUI

/// Proof's Touch Bar.
///
/// You start on Apple's real Touch Bar. Tap fn (press and release) for Proof's bar, tap again
/// to go back. Every Proof page starts with a colored tab strip: tap an icon, or swipe across
/// the strip, to move between pages.
///
/// No volume, brightness or system keys here: Apple's bar is one fn tap away for those.
///
///   ⌂ Home      the app in front's buttons (or basics) · the song · CPU, memory, battery
///   ✦ AI        Undo · live fixes · Fix · Shorter · Formal · English · Italiano · Reply…
///   ♪ Music     song · shuffle ⏮ ⏯ ⏭ repeat · scrubber · open player
///   📋 Clipboard the last things you copied; tap one to paste it
///   📅 Day       Desk's planner as a swipeable timeline: classes, study blocks with your tasks, due dates
///   🎮 Games     Scalp (futures on candles), Dash, Pop, Stack, Echo
///   📞 Call      (during Zoom, Meet, Teams) mic, camera, share, chat, hand, leave; comes up by itself
@MainActor
final class ProofTouchBar: NSObject, NSTouchBarDelegate {
    enum Mode: Equatable { case writing, reading, secure, off }
    enum Page: Equatable { case normal, home, ai, music, clipboard, calendar, game, call }

    static let trayID = NSTouchBarItem.Identifier("app.proof.touchbar.tray")
    private typealias ID = NSTouchBarItem.Identifier
    private static let normalID = ID("app.proof.tb.normal")
    private static let stripID = ID("app.proof.tb.strip")
    private static let homeID = ID("app.proof.tb.home")
    private static let statusID = ID("app.proof.tb.status")
    private static let rowID = ID("app.proof.tb.row")
    private static let musicID = ID("app.proof.tb.music")
    private static let miniID = ID("app.proof.tb.mini")
    private static let statsID = ID("app.proof.tb.stats")
    private static let focusID = ID("app.proof.tb.focus")
    private static let clipsID = ID("app.proof.tb.clips")
    private static let calID = ID("app.proof.tb.cal")
    private static let planSummaryID = ID("app.proof.tb.plansummary")
    private static let dayModeID = ID("app.proof.tb.daymode")
    private static let eventsID = ID("app.proof.tb.events")
    private static let gameID = ID("app.proof.tb.game")
    private static let callID = ID("app.proof.tb.call")

    private let settings: AppSettings
    private let tracker: FocusTracker
    private let engine: CheckEngine
    let runner: ActionRunner
    private let store = TouchBarStore.shared
    private let clipboard = ClipboardHistory.shared
    private let calls = CallMonitor()
    private let agenda = Agenda.shared
    private let openSuggestions: () -> Void

    private let bar = NSTouchBar()
    private var items: [ID: NSTouchBarItem] = [:]
    private var trayItem: NSCustomTouchBarItem?
    private let strip = PageStrip(frame: .zero)

    // Home
    private let homeScroll = NSScrollView()
    private let homeStack = NSStackView()
    private let mini = MiniPlayer(frame: .zero)
    private let statsView = StatsView(frame: .zero)
    private let focusBadge = FocusBadge(frame: .zero)
    private var focus: DeskFocus?
    private var homeWidth: NSLayoutConstraint?
    private var appViews: [NSView] = []
    private var appsKey = ""
    private var lastHomeSignature = ""

    // AI
    private let statusButton = TBButton(title: "Proof")
    private let rowScroll = NSScrollView()
    private let rowStack = NSStackView()
    private var lastRowSignature = ""
    private var lastRowMode: Mode?

    // Music
    private let musicPanel = MusicPanel(frame: .zero)

    // Clipboard, Calendar, Call
    private let clipsScroll = NSScrollView()
    private let clipsStack = NSStackView()
    private var lastClipsSignature = ""
    private lazy var planner = DayPlanner(agenda: agenda)
    private let planSummary = PlanSummaryView(frame: .zero)
    private let planTimeline = PlanTimelineView(frame: .zero)
    private var planTomorrow = false
    private let dayMode = DayModeSwitch(frame: .zero)
    private let agendaStrip = AgendaStripView(frame: .zero)
    private let callScroll = NSScrollView()
    private let callStack = NSStackView()
    private let callClock = TBButton(title: "")
    private var lastCallSignature = ""

    // Game
    private let game = ArcadeView(frame: .zero)

    /// Look (ask about the screen), set by the app delegate.
    var onLook: (() -> Void)?

    private(set) var isShown = false
    private(set) var page: Page = .normal
    var active: Bool { page != .normal }
    private var autoOpened = false
    private var autoCall = false
    private var closedByUser = false
    private var evaluatedMode: Mode?
    private var lastCallApp: CallMonitor.App?
    private var started = false
    private var trayInstalled = false
    private var track: NowPlaying.Track?
    private let stats = LiveStats()
    private var clock: Timer?
    private var ticks = 0
    private var fnMonitors: [Any] = []
    private var fnDownAt: Date?
    private var fnUsedAsModifier = false
    private var bag: Set<AnyCancellable> = []
    private var workspaceToken: NSObjectProtocol?

    init(settings: AppSettings, tracker: FocusTracker, engine: CheckEngine, runner: ActionRunner,
         openSuggestions: @escaping () -> Void) {
        self.settings = settings
        self.tracker = tracker
        self.engine = engine
        self.runner = runner
        self.openSuggestions = openSuggestions
        super.init()
        bar.delegate = self
        buildViews()
    }

    var statusLine: String {
        if !store.enabled { return "Off" }
        return TouchBarSPI.statusLine
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        installTray()
        clipboard.start()
        calls.start()
        agenda.start()

        let triggers: [AnyPublisher<Void, Never>] = [
            tracker.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            engine.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            runner.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            runner.answers.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            store.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            settings.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            clipboard.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            calls.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            agenda.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(triggers)
            .debounce(for: .milliseconds(90), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.update() }
            .store(in: &bag)

        workspaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.closedByUser = false
                if self.page == .ai, !self.holdAI { self.page = .home; self.autoOpened = false }
                self.update()
            }
        }

        // One clock for everything live: call timer every second, stats every 2 s,
        // the song every 3 s, slider positions every 3 s. Only while Proof's bar is up.
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        installFnToggle()
        refreshStats()
        update()
    }

    func stop() {
        fnMonitors.forEach { NSEvent.removeMonitor($0) }
        fnMonitors.removeAll()
        clock?.invalidate()
        game.pause()
        if isShown { TouchBarSPI.dismiss(bar) }
        isShown = false
        if let trayItem, trayInstalled { TouchBarSPI.removeControlStripItem(trayItem) }
        trayInstalled = false
    }

    private func tick() {
        ticks += 1
        refreshCallClock()
        guard isShown, active else { return }
        if ticks % 2 == 0, page == .home { refreshStats() }
        refreshFocus()
        if page == .home { mini.needsDisplay = true }
        if ticks % 3 == 0 {
            if page == .home || page == .music { refreshNowPlaying() }
        }
        if ticks % 30 == 0 { agenda.reload() }
        if ticks % 10 == 0, page == .home || page == .calendar { update() }
    }

    private func installTray() {
        guard TouchBarSPI.canUseControlStrip else { return }
        let item = NSCustomTouchBarItem(identifier: Self.trayID)
        let image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Proof")
            ?? NSImage(named: NSImage.touchBarComposeTemplateName)!
        item.view = NSButton(image: image, target: self, action: #selector(trayTapped))
        trayItem = item
        TouchBarSPI.showCloseBox(false)
        syncTray()
    }

    private func syncTray() {
        guard let trayItem, store.enabled != trayInstalled else { return }
        if store.enabled { TouchBarSPI.addControlStripItem(trayItem) } else { TouchBarSPI.removeControlStripItem(trayItem) }
        trayInstalled = store.enabled
    }

    @objc private func trayTapped() { toggleActive() }

    // MARK: fn toggle

    private func installFnToggle() {
        let handle: (NSEvent) -> Void = { [weak self] event in
            MainActor.assumeIsolated { self?.handleFn(event) }
        }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: handle) {
            fnMonitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: { e in handle(e); return e }) {
            fnMonitors.append(l)
        }
    }

    /// A quick tap on fn (no other key while it's down, released within 0.6 s). Holding fn still works as fn.
    private func handleFn(_ e: NSEvent) {
        guard store.enabled, store.fnToggle else { return }
        if e.type == .keyDown {
            if fnDownAt != nil { fnUsedAsModifier = true }
            return
        }
        let others = e.modifierFlags.intersection([.command, .option, .control, .shift])
        if e.keyCode == 63 {
            if e.modifierFlags.contains(.function) {
                fnDownAt = Date()
                fnUsedAsModifier = !others.isEmpty
            } else if let down = fnDownAt {
                fnDownAt = nil
                if !fnUsedAsModifier, Date().timeIntervalSince(down) < 0.6 { toggleActive() }
            }
        } else if fnDownAt != nil {
            fnUsedAsModifier = true
        }
    }

    func toggleActive() {
        if active {
            autoOpened = false
            autoCall = false
            go(holdAI && page == .ai ? .ai : .normal)
        } else {
            go(calls.inCall ? .call : .home)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.refreshNowPlaying()
                    self?.update()
                }
            }
        }
    }

    // MARK: State

    var mode: Mode {
        guard store.enabled, Permissions.isTrusted, tracker.isRunning else { return .off }
        if tracker.focusedIsSecure || tracker.snapshot?.isSecure == true { return .secure }
        if let id = tracker.currentBundleID, settings.disabledApps.contains(id) { return .reading }
        if let s = tracker.snapshot, s.hasFocusedElement, s.isTextLike { return .writing }
        return .reading
    }

    private var holdAI: Bool { runner.isBusy || runner.answers.isVisible || runner.canUndo }

    func update() {
        guard started else { return }
        syncTray()
        let m = mode
        guard m != .off, TouchBarSPI.canPresent else {
            game.pause()
            if isShown { TouchBarSPI.dismiss(bar); isShown = false }
            return
        }
        if evaluatedMode != m {
            evaluatedMode = m
            closedByUser = false
        }
        followCalls()
        if m == .secure, page == .ai, !holdAI { page = .home; autoOpened = false }
        if store.autoOpenWhileTyping {
            if m == .writing, page == .normal, !closedByUser { page = .ai; autoOpened = true }
            if m != .writing, autoOpened, !holdAI { page = .normal; autoOpened = false }
        }
        if page == .call, !calls.inCall { page = autoCall ? .normal : .home; autoCall = false }

        if store.realAppleBar, page == .normal {
            if isShown { TouchBarSPI.minimize(bar); isShown = false }
            return
        }

        strip.tabs = tabs
        strip.current = page
        switch page {
        case .home: refreshHome(m)
        case .ai: renderRow(m)
        case .clipboard: renderClips()
        case .calendar: if dayMode.mode == .planner { renderPlan() } else { renderCalendar() }
        case .call: renderCall()
        default: break
        }
        applyIdentifiers()

        if page == .game { game.appear() }
        if !isShown {
            TouchBarSPI.present(bar, trayID: Self.trayID.rawValue, fullWidth: true)
            isShown = true
        }
    }

    /// A call starting brings the call page up (even from Apple's bar); ending it puts things back.
    private func followCalls() {
        let now = calls.app
        defer { lastCallApp = now }
        guard now != lastCallApp else { return }
        if now != nil, store.autoCallPage, page == .normal || page == .home {
            autoCall = page == .normal
            page = .call
        }
    }

    private var tabs: [PageStrip.Tab] {
        var t: [PageStrip.Tab] = [
            .init(page: .home, symbol: "house.fill", color: .systemGray),
            .init(page: .ai, symbol: "sparkles", color: .systemPurple),
            .init(page: .music, symbol: "music.note", color: .systemGreen),
            .init(page: .game, symbol: "gamecontroller.fill", color: .systemYellow),
        ]
        if store.showClipboard { t.insert(.init(page: .clipboard, symbol: "doc.on.clipboard", color: .systemOrange), at: t.count - 1) }
        if store.showCalendar { t.insert(.init(page: .calendar, symbol: "calendar", color: .systemRed), at: t.count - 1) }
        if calls.inCall { t.insert(.init(page: .call, symbol: "phone.fill", color: .systemGreen), at: 1) }
        return t
    }

    private func go(_ p: Page) {
        if p != .ai, page == .ai, autoOpened { closedByUser = true; autoOpened = false }
        if page == .game, p != .game { game.pause() }
        page = p
        autoCall = false
        switch p {
        case .music:
            refreshNowPlaying()
        case .home:
            refreshStats()
            refreshFocus()
        case .calendar:
            if agenda.access == .unknown { agenda.connect() } else { agenda.reload() }
            planTomorrow = false
            planTimeline.placeAtNow()
            agendaStrip.scrollToStart()
        case .game:
            game.appear()
        default: break
        }
        if p == .home || p == .normal { runner.answers.close() }
        update()
    }

    private func applyIdentifiers() {
        let ids: [ID]
        switch page {
        case .normal: ids = [Self.normalID]
        case .home:
            var h: [ID] = [Self.stripID, Self.homeID]
            if store.showNowPlaying { h.append(Self.miniID) }
            if store.showStats { h.append(Self.statsID) }
            // A running focus round sits at the very right.
            if focus != nil { h.append(Self.focusID) }
            ids = h
        case .ai: ids = [Self.stripID, Self.statusID, Self.rowID]
        case .music: ids = [Self.stripID, Self.musicID]
        case .clipboard: ids = [Self.stripID, Self.clipsID]
        case .calendar:
            ids = dayMode.mode == .planner ? [Self.stripID, Self.dayModeID, Self.planSummaryID, Self.calID]
                                           : [Self.stripID, Self.dayModeID, Self.eventsID]
        case .game: ids = [Self.stripID, Self.gameID]
        case .call: ids = [Self.stripID, Self.callID]
        }
        if bar.defaultItemIdentifiers != ids { bar.defaultItemIdentifiers = ids }
    }

    private var errorCount: Int { engine.suggestions.filter { $0.category == .correctness }.count }

    // MARK: NSTouchBarDelegate

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        items[identifier]
    }

    // MARK: Building

    private func custom(_ id: ID, _ view: NSView, _ priority: NSTouchBarItem.Priority = .normal) {
        let it = NSCustomTouchBarItem(identifier: id)
        it.view = view
        it.visibilityPriority = priority
        items[id] = it
    }

    /// A horizontally scrolling row: swipe it with a finger when it's wider than the bar.
    private func scrollRow(_ scroll: NSScrollView, _ stack: NSStackView, width: CGFloat, spacing: CGFloat = 8) {
        stack.orientation = .horizontal
        stack.spacing = spacing
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .allowed
        scroll.documentView = stack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: 30).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor).isActive = true
        stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor).isActive = true
        stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor).isActive = true
    }

    private static func set(_ stack: NSStackView, _ views: [NSView], scroll: NSScrollView, toStart: Bool) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        views.forEach { stack.addArrangedSubview($0) }
        stack.layoutSubtreeIfNeeded()
        if toStart { scroll.contentView.scroll(to: .zero) }
    }

    private func buildViews() {
        // Strip
        strip.onSelect = { [weak self] p in self?.go(p) }
        custom(Self.stripID, strip, .high)

        // Proof's copy of Apple's bar (only when you turn off "Normal bar is Apple's real one").
        let normal: [(String, () -> Void)] = [
            ("rectangle.3.group", { SystemControls.openMissionControl() }),
            ("sun.min", { SystemControls.stepBrightness(up: false) }),
            ("sun.max", { SystemControls.stepBrightness(up: true) }),
            ("light.min", { SystemControls.stepKeyboardLight(up: false) }),
            ("light.max", { SystemControls.stepKeyboardLight(up: true) }),
            ("backward.fill", { SystemControls.press(.previous) }),
            ("playpause.fill", { SystemControls.press(.play) }),
            ("forward.fill", { SystemControls.press(.next) }),
            ("speaker.slash.fill", { SystemControls.press(.mute) }),
            ("speaker.wave.1.fill", { SystemControls.press(.soundDown) }),
            ("speaker.wave.3.fill", { SystemControls.press(.soundUp) }),
            ("camera", { SystemControls.openScreenshot() }),
            ("moon.fill", { SystemControls.toggleFocus() }),
        ]
        let normalStack = NSStackView(views: normal.map { Self.iconButton($0.0, width: 64, color: nil, $0.1) })
        normalStack.orientation = .horizontal
        normalStack.spacing = 8
        custom(Self.normalID, normalStack, .high)

        // Home: the app in front's buttons, the song, the stats. Nothing that just opens a page:
        // the tab strip already does that.
        scrollRow(homeScroll, homeStack, width: 390, spacing: 8)
        homeWidth = homeScroll.constraints.first { $0.firstAttribute == .width && $0.secondItem == nil }
        custom(Self.homeID, homeScroll, .high)
        focusBadge.widthAnchor.constraint(equalToConstant: 84).isActive = true
        custom(Self.focusID, focusBadge, .high)
        mini.widthAnchor.constraint(equalToConstant: 196).isActive = true
        mini.onPlayPause = { [weak self] in self?.playPause() }
        mini.onOpen = { [weak self] in self?.go(.music) }
        mini.onAllow = { [weak self] in
            NowPlaying.connect()
            self?.refreshNowPlaying(after: 3)
        }
        custom(Self.miniID, mini)
        statsView.widthAnchor.constraint(equalToConstant: 140).isActive = true
        statsView.onTap = { SystemControls.openActivityMonitor() }
        custom(Self.statsID, statsView)

        // AI
        statusButton.font = .systemFont(ofSize: 13, weight: .semibold)
        custom(Self.statusID, statusButton, .high)
        scrollRow(rowScroll, rowStack, width: 520)
        custom(Self.rowID, rowScroll)

        // Music
        musicPanel.widthAnchor.constraint(equalToConstant: 720).isActive = true
        musicPanel.onPlayPause = { [weak self] in self?.playPause() }
        musicPanel.onPrevious = { [weak self] in
            guard let self else { return }
            NowPlaying.command(self.track, "previous track", fallback: .previous)
            self.refreshNowPlaying(after: 0.4)
        }
        musicPanel.onNext = { [weak self] in
            guard let self else { return }
            NowPlaying.command(self.track, "next track", fallback: .next)
            self.refreshNowPlaying(after: 0.4)
        }
        musicPanel.onShuffle = { [weak self] in
            guard let self, let t = self.track else { return }
            NowPlaying.toggleShuffle(t)
            self.refreshNowPlaying(after: 0.25)
        }
        musicPanel.onRepeat = { [weak self] in
            guard let self, let t = self.track else { return }
            NowPlaying.toggleRepeat(t)
            self.refreshNowPlaying(after: 0.25)
        }
        musicPanel.onOpen = { [weak self] in NowPlaying.open(self?.track) }
        musicPanel.onAllow = { [weak self] in
            NowPlaying.connect()
            self?.refreshNowPlaying(after: 3)
        }
        musicPanel.onSeek = { [weak self] f in
            guard let self, let t = self.track, t.duration > 0 else { return }
            NowPlaying.seek(t, to: f * t.duration)
            self.refreshNowPlaying(after: 0.3)
        }
        custom(Self.musicID, musicPanel, .high)

        // Clipboard, Calendar, Call
        scrollRow(clipsScroll, clipsStack, width: 720)
        custom(Self.clipsID, clipsScroll)
        dayMode.mode = DayModeSwitch.Mode(rawValue: UserDefaults.standard.string(forKey: "tb.dayMode") ?? "") ?? .planner
        dayMode.widthAnchor.constraint(equalToConstant: 64).isActive = true
        dayMode.onChange = { [weak self] m in
            UserDefaults.standard.set(m.rawValue, forKey: "tb.dayMode")
            self?.update()
        }
        custom(Self.dayModeID, dayMode, .high)
        agendaStrip.widthAnchor.constraint(equalToConstant: 640).isActive = true
        agendaStrip.heightAnchor.constraint(equalToConstant: 30).isActive = true
        agendaStrip.onTap = { e in
            if let url = e.joinURL { NSWorkspace.shared.open(url) } else { Agenda.openCalendarApp() }
        }
        custom(Self.eventsID, agendaStrip)
        planSummary.widthAnchor.constraint(equalToConstant: 148).isActive = true
        planSummary.onFlip = { [weak self] in
            guard let self else { return }
            self.planTomorrow.toggle()
            self.renderPlan()
        }
        custom(Self.planSummaryID, planSummary, .high)
        planTimeline.widthAnchor.constraint(equalToConstant: 500).isActive = true
        planTimeline.heightAnchor.constraint(equalToConstant: 30).isActive = true
        planTimeline.onTap = { [weak self] block in
            guard let self else { return }
            self.planSummary.show(block)
            if block.kind == .cls, let url = block.event?.joinURL { NSWorkspace.shared.open(url) }
        }
        custom(Self.calID, planTimeline)
        scrollRow(callScroll, callStack, width: 720, spacing: 10)
        custom(Self.callID, callScroll)
        callClock.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        callClock.handler = { [weak self] in self?.calls.focusCallWindow() }

        // Game
        game.widthAnchor.constraint(equalToConstant: 720).isActive = true
        game.heightAnchor.constraint(equalToConstant: 30).isActive = true
        custom(Self.gameID, game)
    }

    private func playPause() {
        NowPlaying.command(track, "playpause", fallback: .play)
        refreshNowPlaying(after: 0.3)
    }

    private static func iconButton(_ symbol: String, width: CGFloat, color: NSColor?, _ action: @escaping () -> Void) -> TBButton {
        let b = TBButton(title: "", symbol: symbol, color: color, handler: action)
        b.widthAnchor.constraint(equalToConstant: width).isActive = true
        return b
    }

    // MARK: Home

    private func refreshHome(_ m: Mode) {
        refreshApps()
        let sig = "\(store.showAppControls)|" + appsKey
        guard sig != lastHomeSignature else { return }
        lastHomeSignature = sig
        Self.set(homeStack, store.showAppControls ? appViews : [], scroll: homeScroll, toStart: true)
    }

    /// Rebuilds the app buttons when the front app (or your custom buttons) change.
    private func refreshApps() {
        let app = NSWorkspace.shared.frontmostApplication
        let id = app?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? tracker.currentBundleID : app?.bundleIdentifier
        let mine = store.customButtons.filter { $0.bundleID == id }
            .map { "\($0.title)\($0.symbol)\($0.shortcut.keyCode).\($0.shortcut.modifiers)" }.joined(separator: ",")
        let key = "\(id ?? "-")|\(mine)|\(store.hiddenBuiltIns.contains(id ?? ""))"
        guard key != appsKey else { return }
        appsKey = key
        appViews = []
        var controls = AppControls.controls(for: id)
        let generic = controls.isEmpty
        if generic { controls = AppControls.basics }
        if let icon = NSRunningApplication.runningApplications(withBundleIdentifier: id ?? "").first?.icon {
            let iv = NSImageView(image: icon)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.widthAnchor.constraint(equalToConstant: 26).isActive = true
            iv.heightAnchor.constraint(equalToConstant: 26).isActive = true
            appViews.append(iv)
        }
        for c in controls {
            let color = generic ? NSColor.white.withAlphaComponent(0.2) : NSColor.systemBlue.withAlphaComponent(0.45)
            let b = TBButton(title: c.title, symbol: c.symbol, color: color) { AppControls.perform(c) }
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
            appViews.append(b)
        }
    }

    /// A Desk focus round: the hourglass takes the left of Home, and the app buttons make room.
    private func refreshFocus() {
        let f = DeskFocus.current()
        let changed = (f == nil) != (focus == nil)
        focus = f
        focusBadge.focus = f
        homeWidth?.constant = f == nil ? 390 : 300
        if changed, page == .home { update() }
    }

    private func refreshStats() {
        guard store.showStats else { return }
        statsView.sample = stats.sample()
    }

    private func refreshNowPlaying(after delay: Double = 0) {
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { self?.refreshNowPlaying() }
            }
            return
        }
        let t = NowPlaying.current()
        track = t
        mini.track = t
        musicPanel.track = t
        mini.blocked = NowPlaying.blocked
        musicPanel.blocked = NowPlaying.blocked
        let art = NowPlaying.artwork(t?.artworkURL) { [weak self] in
            guard let self, let url = self.track?.artworkURL else { return }
            let loaded = NowPlaying.artwork(url) {}
            self.mini.artwork = loaded
            self.musicPanel.artwork = loaded
        }
        if art != nil || t?.artworkURL == nil {
            mini.artwork = art
            musicPanel.artwork = art
        }
    }

    // MARK: Clipboard

    private func renderClips() {
        let sig = clipboard.clips.map(\.id.uuidString).joined()
        guard sig != lastClipsSignature else { return }
        lastClipsSignature = sig
        var views: [NSView] = []
        if clipboard.clips.isEmpty {
            views.append(TBButton(title: "Copy something and it shows up here", symbol: "doc.on.clipboard", color: nil) {})
        }
        for clip in clipboard.clips {
            let b = TBButton(title: ClipboardHistory.preview(clip.text), symbol: clip.kind.symbol,
                             color: clip.kind.color.withAlphaComponent(0.45)) { [weak self] in
                self?.clipboard.paste(clip)
            }
            b.toolTip = clip.text
            views.append(b)
        }
        if !clipboard.clips.isEmpty {
            views.append(Self.divider())
            views.append(Self.iconButton("trash", width: 50, color: NSColor.systemRed.withAlphaComponent(0.4)) { [weak self] in
                self?.clipboard.clear()
            })
        }
        Self.set(clipsStack, views, scroll: clipsScroll, toStart: true)
    }

    // MARK: Calendar

    /// Calendar view: the next two weeks, swipeable, grouped by day.
    private func renderCalendar() {
        agendaStrip.events = agenda.upcoming(days: 14)
    }

    /// Today's (or tomorrow's) plan from Desk's planner engine.
    private func renderPlan() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let day = planTomorrow ? (cal.date(byAdding: .day, value: 1, to: today) ?? today) : today
        let plan = planner.plan(for: day)
        planSummary.isToday = !planTomorrow
        planSummary.plan = plan
        planTimeline.isToday = !planTomorrow
        planTimeline.plan = plan
    }

    // MARK: Call

    private var callElapsed: String {
        guard let since = calls.since else { return "" }
        let s = Int(Date().timeIntervalSince(since))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func refreshCallClock() {
        guard calls.inCall else { return }
        callClock.configure(title: "● \(calls.app?.rawValue ?? "") \(callElapsed)", symbol: nil,
                            color: NSColor.systemRed.withAlphaComponent(0.45))
    }

    private func renderCall() {
        let sig = "\(calls.app?.rawValue ?? "")|\(calls.micOff)|\(calls.camOff)"
        guard sig != lastCallSignature else { return }
        lastCallSignature = sig
        refreshCallClock()
        let mic = TBButton(title: calls.micOff ? "Unmute" : "Mute", symbol: calls.micOff ? "mic.slash.fill" : "mic.fill",
                           color: calls.micOff ? NSColor.systemRed.withAlphaComponent(0.7) : NSColor.systemGreen.withAlphaComponent(0.6)) { [weak self] in
            self?.calls.toggleMic()
        }
        let cam = TBButton(title: calls.camOff ? "Camera off" : "Camera", symbol: calls.camOff ? "video.slash.fill" : "video.fill",
                           color: calls.camOff ? NSColor.systemRed.withAlphaComponent(0.6) : NSColor.systemGreen.withAlphaComponent(0.5)) { [weak self] in
            self?.calls.toggleCamera()
        }
        let share = TBButton(title: "Share", symbol: "rectangle.on.rectangle", color: NSColor.systemBlue.withAlphaComponent(0.45)) { [weak self] in
            self?.calls.share()
        }
        let chat = TBButton(title: "Chat", symbol: "bubble.left.and.bubble.right.fill", color: NSColor.systemTeal.withAlphaComponent(0.45)) { [weak self] in
            self?.calls.chat()
        }
        let hand = TBButton(title: "Hand", symbol: "hand.raised.fill", color: NSColor.systemYellow.withAlphaComponent(0.45)) { [weak self] in
            self?.calls.raiseHand()
        }
        let leave = TBButton(title: "Leave", symbol: "phone.down.fill", color: NSColor.systemRed.withAlphaComponent(0.85)) { [weak self] in
            self?.calls.leave()
        }
        for b in [mic, cam] { b.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true }
        Self.set(callStack, [callClock, mic, cam, share, chat, hand, leave], scroll: callScroll, toStart: true)
    }

    // MARK: AI page

    private func rowSignature(_ m: Mode) -> String {
        let actions = (m == .writing ? store.writeActions : store.readActions)
            .map { "\($0.id):\($0.title):\($0.symbol):\($0.output.rawValue)" }.joined(separator: ",")
        let sugg = store.showSuggestions && m == .writing ? engine.suggestions.prefix(8).map(\.id).joined(separator: ",") : ""
        return "\(m)|\(runner.isBusy)|\(runner.canUndo)|\(runner.answers.hasAnswer)|\(sugg)|\(actions)"
    }

    private func renderRow(_ m: Mode) {
        let reading = m != .writing
        renderStatus(reading: reading)

        let sig = rowSignature(m)
        guard sig != lastRowSignature else { return }
        lastRowSignature = sig
        let modeChanged = lastRowMode != m
        lastRowMode = m

        var views: [NSView] = []
        let busy = runner.isBusy
        views.append(TBButton(title: "Look", symbol: "viewfinder", color: NSColor.systemTeal.withAlphaComponent(0.55)) { [weak self] in
            self?.onLook?()
        })
        if runner.canUndo {
            views.append(TBButton(title: "Undo", symbol: "arrow.uturn.backward", color: .systemGray) { [weak self] in
                self?.runner.undo()
            })
        }
        if runner.answers.hasAnswer {
            views.append(TBButton(title: "Paste answer", symbol: "doc.on.clipboard", color: .systemGreen) { [weak self] in
                self?.runner.answers.pasteIntoApp()
            })
            views.append(TBButton(title: "Close", symbol: "xmark", color: nil) { [weak self] in
                self?.runner.answers.close()
            })
        }
        if !reading, store.showSuggestions, !busy {
            for s in engine.suggestions.prefix(8) {
                views.append(TBButton(title: Self.chipText(s), symbol: nil, color: NSColor(s.category.color)) { [weak self] in
                    guard let self else { return }
                    Task { await self.engine.accept(s) }
                })
            }
            if !engine.suggestions.isEmpty { views.append(Self.divider()) }
        }
        let actions = reading ? store.readActions : store.writeActions
        for action in actions {
            let b = TBButton(title: action.title, symbol: action.symbol.isEmpty ? nil : action.symbol,
                             color: action.output == .answer || reading ? NSColor.systemIndigo.withAlphaComponent(0.55)
                                                                        : NSColor.systemPurple.withAlphaComponent(0.35)) { [weak self] in
                self?.runner.run(action, reading: reading)
            }
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 84).isActive = true
            b.isEnabled = !busy
            views.append(b)
        }
        if actions.isEmpty {
            views.append(TBButton(title: "No buttons on: Proof Settings → Touch Bar", symbol: nil, color: nil) {})
        }
        Self.set(rowStack, views, scroll: rowScroll, toStart: modeChanged || runner.canUndo || runner.answers.hasAnswer)
    }

    private func renderStatus(reading: Bool) {
        let b = statusButton
        switch runner.phase {
        case .working(let title):
            b.configure(title: "\(title)…", symbol: "hourglass", color: .systemPurple)
            b.handler = { [weak self] in self?.runner.cancel() }
            return
        case .done(let message):
            b.configure(title: message, symbol: "checkmark", color: .systemGreen)
            b.handler = nil
            return
        case .failed(let message):
            b.configure(title: message, symbol: "exclamationmark.triangle", color: .systemOrange)
            b.handler = nil
            return
        case .idle:
            break
        }
        if reading {
            b.configure(title: "Selection", symbol: "text.viewfinder", color: nil)
            b.handler = nil
            return
        }
        let errors = errorCount
        let all = engine.suggestions.count
        if errors > 0 {
            b.configure(title: "Fix all \(errors)", symbol: "checkmark.seal", color: NSColor(IssueCategory.correctness.color))
            b.handler = { [weak self] in
                guard let self else { return }
                Task { await self.engine.acceptAllCorrectness() }
            }
        } else if all > 0 {
            b.configure(title: "\(all) tip\(all == 1 ? "" : "s")", symbol: "lightbulb", color: NSColor(IssueCategory.clarity.color))
            b.handler = { [weak self] in self?.openSuggestions() }
        } else {
            switch engine.status {
            case .checking: b.configure(title: "Checking", symbol: "ellipsis", color: nil)
            case .ready: b.configure(title: "Looks good", symbol: "checkmark.seal.fill", color: nil)
            case .off: b.configure(title: "Check off", symbol: "pause.circle", color: nil)
            case .error: b.configure(title: "Check failed", symbol: "exclamationmark.triangle", color: .systemOrange)
            case .idle: b.configure(title: "Proof", symbol: "checkmark.seal", color: nil)
            }
            b.handler = { [weak self] in self?.openSuggestions() }
        }
    }

    private static func chipText(_ s: Suggestion) -> String {
        func cut(_ t: String, _ n: Int) -> String { t.count > n ? String(t.prefix(n - 1)) + "…" : t }
        let to = s.replacement.isEmpty ? "remove" : cut(s.replacement, 18)
        return "\(cut(s.original, 14)) → \(to)"
    }

    private static func divider() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.25).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true
        v.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return v
    }
}

/// Touch Bar button with a closure instead of target/action.
final class TBButton: NSButton {
    var handler: (() -> Void)?

    convenience init(title: String) {
        self.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        target = self
        action = #selector(fire)
    }

    convenience init(title: String, symbol: String?, color: NSColor?, handler: @escaping () -> Void) {
        self.init(title: title)
        configure(title: title, symbol: symbol, color: color)
        self.handler = handler
    }

    private var symbolName: String?

    /// Only touches what changed, so live widgets refreshing every few seconds don't flicker.
    func configure(title: String, symbol: String?, color: NSColor?) {
        if self.title != title { self.title = title }
        if symbol != symbolName || image == nil && symbol != nil {
            symbolName = symbol
            image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        }
        let position: NSControl.ImagePosition = image == nil ? .noImage : title.isEmpty ? .imageOnly : .imageLeading
        if imagePosition != position { imagePosition = position }
        if bezelColor != color { bezelColor = color }
    }

    @objc private func fire() { handler?() }
}
