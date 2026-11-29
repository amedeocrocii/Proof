import AppKit
import Carbon
import Darwin
import IOKit.ps

/// CPU, memory and battery for the Touch Bar's stats readout. Sampled every 2 seconds,
/// only while the bar is on screen.
@MainActor
final class LiveStats {
    struct Sample {
        var cpu: Int
        var memory: Int
        var battery: Int?
        var charging: Bool
        /// macOS memory pressure: 1 normal, 2 warning, 4 critical. This, not the %, says whether RAM is short.
        var pressure: Int = 1
    }

    private var lastTicks: [UInt32]?

    func sample() -> Sample {
        let b = battery()
        return Sample(cpu: cpuPercent(), memory: memoryPercent(), battery: b.level, charging: b.charging, pressure: Self.pressure())
    }

    private func cpuPercent() -> Int {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let t = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]   // user, system, idle, nice
        defer { lastTicks = t }
        guard let prev = lastTicks else { return 0 }
        let d = zip(t, prev).map { Double($0 &- $1) }
        let total = d.reduce(0, +)
        guard total > 0 else { return 0 }
        return Int(((d[0] + d[1] + d[3]) / total * 100).rounded())
    }

    static func pressure() -> Int {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 1 }
        return Int(level)
    }

    private func memoryPercent() -> Int {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let page = Double(vm_kernel_page_size)
        // Same idea as Activity Monitor's "Memory Used": app + wired + compressed.
        let used = (Double(stats.internal_page_count) - Double(stats.purgeable_count)
                    + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard total > 0 else { return 0 }
        return min(100, max(0, Int((used / total * 100).rounded())))
    }

    private func battery() -> (level: Int?, charging: Bool) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return (nil, false) }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let current = desc["Current Capacity"] as? Int,
                  let max = desc["Max Capacity"] as? Int, max > 0 else { continue }
            let charging = (desc["Is Charging"] as? Bool) ?? false
            return (Int((Double(current) / Double(max) * 100).rounded()), charging)
        }
        return (nil, false)
    }
}

/// What's playing in Spotify or Music, and their controls. Asked only when one of them is
/// already running, so Proof never launches them. macOS asks once to let Proof talk to each.
@MainActor
enum NowPlaying {
    struct Track: Equatable {
        let player: String      // "Spotify" or "Music"
        let title: String
        let artist: String
        let playing: Bool
        let shuffle: Bool
        let repeating: Bool
        let position: Double    // seconds
        let duration: Double    // seconds
        let fetchedAt: Date
        var artworkURL: URL? = nil

        /// Where the song is now, counting forward between polls while it plays.
        func position(at date: Date) -> Double {
            playing ? min(duration, position + date.timeIntervalSince(fetchedAt)) : position
        }
    }

    private static let players: [(bundleID: String, name: String)] = [
        ("com.spotify.client", "Spotify"),
        ("com.apple.Music", "Music"),
    ]

    /// A player that's running but won't let Proof read it (permission denied or never answered).
    private(set) static var blocked: String?
    private static var asked: Set<String> = []

    static func current() -> Track? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        var paused: Track?
        var deniedPlayer: String?
        for p in players where running.contains(p.bundleID) {
            askOnce(p.bundleID)
            switch read(p.name) {
            case .track(let t):
                if t.playing { blocked = nil; return t }
                paused = paused ?? t
            case .denied:
                deniedPlayer = deniedPlayer ?? p.name
            case .nothing:
                break
            }
        }
        blocked = paused == nil ? deniedPlayer : nil
        return paused
    }

    private enum Read { case track(Track), denied, nothing }

    /// Each field in its own `try`, so one property the player refuses (ads, podcasts, local files)
    /// can't blank the whole thing. Numbers come back as text and are parsed here, because the
    /// Italian locale writes 12,5 where Swift expects 12.5.
    private static func read(_ app: String) -> Read {
        let S = "|~|"
        let extras = app == "Spotify" ? """
              try
                set art to artwork url of t
              end try
              try
                set sh to shuffling
              end try
              try
                set rp to repeating
              end try
              try
                set dur to (duration of t) / 1000
              end try
            """ : """
              try
                set sh to shuffle enabled
              end try
              try
                set rp to (song repeat is not off)
              end try
              try
                set dur to duration of t
              end try
            """
        let source = """
        set S to "\(S)"
        tell application "\(app)"
          if player state is stopped then return "STOPPED"
          set t to current track
          set ps to "paused"
          if player state is playing then set ps to "playing"
          set nm to ""
          set ar to ""
          set pos to 0
          set dur to 0
          set sh to false
          set rp to false
          set art to ""
          try
            set nm to name of t
          end try
          try
            set ar to artist of t
          end try
          try
            set pos to player position
          end try
        \(extras)
        end tell
        return nm & S & ar & S & ps & S & (sh as text) & S & (rp as text) & S & (pos as text) & S & (dur as text) & S & art
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return .nothing }
        let result = script.executeAndReturnError(&error)
        if let error {
            let n = error[NSAppleScript.errorNumber] as? Int ?? 0
            return n == -1743 || n == -1744 ? .denied : .nothing
        }
        guard let out = result.stringValue, !out.isEmpty, out != "STOPPED" else { return .nothing }
        let p = out.components(separatedBy: S)
        guard p.count >= 7 else { return .nothing }
        func num(_ x: String) -> Double { Double(x.replacingOccurrences(of: ",", with: ".")) ?? 0 }
        return .track(Track(player: app, title: p[0].isEmpty ? app : p[0], artist: p[1], playing: p[2] == "playing",
                            shuffle: p[3] == "true", repeating: p[4] == "true",
                            position: num(p[5]), duration: max(1, num(p[6])), fetchedAt: Date(),
                            artworkURL: p.count > 7 && !p[7].isEmpty ? URL(string: p[7]) : nil))
    }

    // MARK: Artwork

    struct Artwork {
        let image: NSImage
        /// The cover's average color, brightened a little, for tinting the widgets.
        let tint: NSColor
    }

    private static var artCache: [URL: Artwork] = [:]
    private static var artLoading: Set<URL> = []

    /// The cover for a track: from the cache right away, or nil now and `loaded` once it's downloaded.
    static func artwork(_ url: URL?, loaded: @escaping @MainActor () -> Void) -> Artwork? {
        guard let url else { return nil }
        if let hit = artCache[url] { return hit }
        guard !artLoading.contains(url) else { return nil }
        artLoading.insert(url)
        Task {
            defer { artLoading.remove(url) }
            guard let fetched = try? await URLSession.shared.data(from: url), let image = NSImage(data: fetched.0) else { return }
            if artCache.count > 40 { artCache.removeAll() }
            artCache[url] = Artwork(image: image, tint: averageColor(image))
            loaded()
        }
        return nil
    }

    private static func averageColor(_ image: NSImage) -> NSColor {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32)
        guard let rep, let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return .systemGreen }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .medium
        image.draw(in: NSRect(x: 0, y: 0, width: 1, height: 1))
        NSGraphicsContext.restoreGraphicsState()
        guard let c = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB) else { return .systemGreen }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return NSColor(calibratedHue: h, saturation: min(1, s * 1.2 + 0.1), brightness: max(0.55, min(0.95, b * 1.3)), alpha: 1)
    }

    /// The first time a player is seen running, ask macOS for permission off the main thread,
    /// so the "Proof wants to control Spotify" prompt actually appears.
    private static func askOnce(_ bundleID: String) {
        guard !asked.contains(bundleID) else { return }
        asked.insert(bundleID)
        Task.detached { _ = automationStatus(bundleID, ask: true) }
    }

    /// 0 allowed, -1743 denied, -1744 not asked yet, -600 not running.
    nonisolated static func automationStatus(_ bundleID: String, ask: Bool) -> OSStatus {
        var target = AEAddressDesc()
        let created: OSErr = bundleID.withCString { ptr in
            AECreateDesc(DescType(typeApplicationBundleID), ptr, Int(strlen(ptr)), &target)
        }
        guard created == noErr else { return OSStatus(created) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
    }

    /// The Allow button: asks again; if you said no before, opens Privacy → Automation.
    static func connect() {
        guard let name = blocked, let id = players.first(where: { $0.name == name })?.bundleID else { return }
        Task.detached {
            let status = automationStatus(id, ask: true)
            if status == -1743, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                await MainActor.run { _ = NSWorkspace.shared.open(url) }
            }
        }
    }

    /// Sends a command to the player that's playing; falls back to the media keys.
    static func command(_ track: Track?, _ cmd: String, fallback: SystemControls.AuxKey?) {
        if let t = track {
            SystemControls.runScript("tell application \"\(t.player)\" to \(cmd)")
        } else if let fallback {
            SystemControls.press(fallback)
        }
    }

    static func seek(_ t: Track, to seconds: Double) {
        SystemControls.runScript("tell application \"\(t.player)\" to set player position to \(Int(seconds.rounded()))")
    }

    static func toggleShuffle(_ t: Track) {
        let cmd = t.player == "Spotify" ? "set shuffling to not shuffling" : "set shuffle enabled to not shuffle enabled"
        SystemControls.runScript("tell application \"\(t.player)\" to \(cmd)")
    }

    static func toggleRepeat(_ t: Track) {
        let cmd = t.player == "Spotify"
            ? "set repeating to not repeating"
            : "if song repeat is off then\nset song repeat to all\nelse\nset song repeat to off\nend if"
        SystemControls.runScript("tell application \"\(t.player)\"\n\(cmd)\nend tell")
    }

    static func open(_ t: Track?) {
        let id = t?.player == "Music" ? "com.apple.Music" : "com.spotify.client"
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
