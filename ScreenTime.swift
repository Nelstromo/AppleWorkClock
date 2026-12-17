// ScreenTime.swift - menu bar work-time tracker + pomodoro timer.
//
// Work time ("TW: 02:14"): counts only while the display is on, the screen is
// unlocked, and you've used the mouse/keyboard within the last 6 minutes.
// After 6 idle minutes it stops and removes those 6 minutes. Resets at midnight.
// A focused Google Meet (Chrome tab or the Meet app) counts as activity.
//
// Pomodoro ("F: 24:58" / "B: 03:29"): counts down focus and break segments,
// plays a soft gong at each change, and waits 15 seconds before starting the
// next segment automatically.
//
// Build (Info.plist sits next to this file; it lets macOS ask permission to read Chrome's tab):
//   swiftc -O -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ScreenTime.swift -o ScreenTime \
//     -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
// Start: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.user.screentime.plist
// (First run ever: nohup ~/bin/ScreenTime >/dev/null 2>&1 &  — it then starts itself at every login.)
import Cocoa

enum Phase {
    case focus, rest
    var letter: String { self == .focus ? "F" : "B" }
    var name: String { self == .focus ? "Focus" : "Break" }
    var next: Phase { self == .focus ? .rest : .focus }
}

enum Pomo {
    case stopped
    case running(end: Date)
    case paused(remaining: TimeInterval)
    case grace(until: Date)   // `phase` already holds the segment that starts at `until`
}

class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let defaults = UserDefaults.standard
    let idleLimit: TimeInterval = 6 * 60
    let graceSeconds: TimeInterval = 15

    // Work time
    var day = Calendar.current.startOfDay(for: Date())
    var banked: TimeInterval = 0      // active seconds already counted today
    var segmentStart: Date?           // start of the current active stretch
    var displayOn = true
    var locked = false
    var meetSeen: Date?               // last time Google Meet was the focused window
    var lastMeetCheck = Date.distantPast
    let chromeURLScript = NSAppleScript(source:
        "tell application id \"com.google.Chrome\" to get URL of active tab of front window")

    // Pomodoro
    var phase = Phase.focus
    var pomo = Pomo.stopped
    var focusMinutes = 25
    var breakMinutes = 5
    var showPomodoro = false

    lazy var gong: NSSound? = makeGong()
    var ticks = 0

    func applicationDidFinishLaunching(_ n: Notification) {
        if defaults.double(forKey: "day") == day.timeIntervalSince1970 {
            banked = defaults.double(forKey: "seconds")
        }
        if defaults.integer(forKey: "focusMinutes") > 0 { focusMinutes = defaults.integer(forKey: "focusMinutes") }
        if defaults.integer(forKey: "breakMinutes") > 0 { breakMinutes = defaults.integer(forKey: "breakMinutes") }
        showPomodoro = defaults.bool(forKey: "showPomodoro")
        installLoginItem()

        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            ws.addObserver(self, selector: #selector(displayDidSleep), name: name, object: nil)
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            ws.addObserver(self, selector: #selector(displayDidWake), name: name, object: nil)
        }
        let dist = DistributedNotificationCenter.default()
        dist.addObserver(self, selector: #selector(didLock),
                         name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        dist.addObserver(self, selector: #selector(didUnlock),
                         name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)

        // .common mode keeps the timer running while the menu or a dialog is open.
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    func applicationWillTerminate(_ n: Notification) { save() }

    // MARK: Login item

    // Writes ~/Library/LaunchAgents/com.user.screentime.plist so macOS starts
    // this binary at login. Only rewritten if the binary's path changed.
    func installLoginItem() {
        guard let exe = Bundle.main.executablePath else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        let file = dir.appendingPathComponent("com.user.screentime.plist")
        let plist: [String: Any] = ["Label": "com.user.screentime", "ProgramArguments": [exe], "RunAtLoad": true]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        if (try? Data(contentsOf: file)) == data { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file)
    }

    // MARK: Events

    @objc func displayDidSleep() { displayOn = false; tick(); save() }
    @objc func displayDidWake()  { displayOn = true;  tick() }
    @objc func didLock()         { locked = true;     tick(); save() }
    @objc func didUnlock()       { locked = false;    tick() }

    @objc func tick() {
        let now = Date()
        updateWork(now)
        advancePomodoro(now)
        item.button?.title = showPomodoro ? pomoText(now) : "TW: " + hhmm(workTotal(now))
        ticks += 1
        if ticks % 15 == 0 { save() }
    }

    // MARK: Work time

    func secondsSinceInput() -> TimeInterval {
        // Time since any mouse/keyboard/trackpad event. Needs no special permission.
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    // Idle time, except that a focused Google Meet counts as activity.
    func effectiveIdle(_ now: Date) -> TimeInterval {
        var idle = secondsSinceInput()
        // Only look for Meet once you've been idle a minute, and at most every 10 s.
        if displayOn && !locked && idle >= 60 && now.timeIntervalSince(lastMeetCheck) >= 10 {
            lastMeetCheck = now
            if meetIsFocused() { meetSeen = now }
        }
        if let seen = meetSeen { idle = min(idle, now.timeIntervalSince(seen)) }
        return idle
    }

    func meetIsFocused() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        let id = front.bundleIdentifier ?? ""
        // Installed "Google Meet" app (a Chrome web app). No permission needed.
        if id.hasPrefix("com.google.Chrome.app."),
           (front.localizedName ?? "").localizedCaseInsensitiveContains("meet") { return true }
        // A regular Chrome window: ask Chrome for the active tab's address.
        // macOS asks once for permission to control Chrome (no admin needed).
        guard id == "com.google.Chrome" else { return false }
        var err: NSDictionary?
        let url = chromeURLScript?.executeAndReturnError(&err).stringValue ?? ""
        return url.contains("meet.google.com")
    }

    func updateWork(_ now: Date) {
        rollover(now)
        let idle = effectiveIdle(now)
        let active = displayOn && !locked && idle < idleLimit
        if active && segmentStart == nil {
            segmentStart = max(now.addingTimeInterval(-idle), day)
        } else if !active, let start = segmentStart {
            // Went idle: count only up to the last input. Locked/slept: count up to now.
            let end = idle >= idleLimit ? now.addingTimeInterval(-idle) : now
            banked += max(0, end.timeIntervalSince(start))
            segmentStart = nil
        }
    }

    func rollover(_ now: Date) {
        let today = Calendar.current.startOfDay(for: now)
        guard today != day else { return }
        day = today
        banked = 0
        if segmentStart != nil { segmentStart = today }
    }

    func workTotal(_ now: Date) -> TimeInterval {
        banked + (segmentStart.map { now.timeIntervalSince($0) } ?? 0)
    }

    // MARK: Pomodoro

    func length(_ p: Phase) -> TimeInterval {
        TimeInterval((p == .focus ? focusMinutes : breakMinutes) * 60)
    }

    func begin(_ p: Phase) {
        phase = p
        pomo = .running(end: Date().addingTimeInterval(length(p)))
    }

    func advancePomodoro(_ now: Date) {
        switch pomo {
        case .running(let end) where now >= end:
            playGong()                         // segment ended
            phase = phase.next
            pomo = .grace(until: now.addingTimeInterval(graceSeconds))
        case .grace(let until) where now >= until:
            begin(phase)
            playGong()                         // next segment started
        default:
            break
        }
    }

    func pomoText(_ now: Date) -> String {
        switch pomo {
        case .stopped:
            return "F: " + mmss(length(.focus))
        case .running(let end):
            return "\(phase.letter): " + mmss(end.timeIntervalSince(now))
        case .paused(let remaining):
            return "\(phase.letter): " + mmss(remaining) + " \u{23F8}\u{FE0E}"
        case .grace(let until):
            let s = Int(max(0, until.timeIntervalSince(now)).rounded(.up))
            return "\(phase.letter) in \(s)s"
        }
    }

    @objc func startFocus() { begin(.focus); showPomodoro = true; save(); tick() }
    @objc func pause() {
        if case .running(let end) = pomo { pomo = .paused(remaining: end.timeIntervalSinceNow) }
        tick()
    }
    @objc func resume() {
        if case .paused(let r) = pomo { pomo = .running(end: Date().addingTimeInterval(r)) }
        tick()
    }
    @objc func skip()      { begin(phase.next); tick() }
    @objc func startNow()  { begin(phase); playGong(); tick() }
    @objc func stop()      { pomo = .stopped; phase = .focus; tick() }
    @objc func showWork()  { showPomodoro = false; save(); tick() }
    @objc func showPomo()  { showPomodoro = true; save(); tick() }

    @objc func setFocus(_ sender: NSMenuItem) {
        let pick = sender.tag > 0 ? Optional(sender.tag) : askMinutes("Focus length", current: focusMinutes)
        if let m = pick { focusMinutes = m; save(); tick() }
    }
    @objc func setBreak(_ sender: NSMenuItem) {
        let pick = sender.tag > 0 ? Optional(sender.tag) : askMinutes("Break length", current: breakMinutes)
        if let m = pick { breakMinutes = m; save(); tick() }
    }

    func askMinutes(_ title: String, current: Int) -> Int? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Minutes (1–180):"
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        field.stringValue = "\(current)"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn,
              let m = Int(field.stringValue.trimmingCharacters(in: .whitespaces)),
              (1...180).contains(m) else { return nil }
        return m
    }

    func playGong() {
        gong?.stop()
        gong?.play()
    }

    // MARK: Menu (rebuilt each time it opens)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let now = Date()
        info(menu, "Work time today: " + hhmm(workTotal(now)))
        info(menu, "Pomodoro: " + pomoText(now))
        menu.addItem(.separator())

        add(menu, "Show Work Time", #selector(showWork)).state = showPomodoro ? .off : .on
        add(menu, "Show Pomodoro", #selector(showPomo)).state = showPomodoro ? .on : .off
        menu.addItem(.separator())

        switch pomo {
        case .stopped:
            add(menu, "Start Focus", #selector(startFocus))
        case .running:
            add(menu, "Pause", #selector(pause))
            add(menu, "Skip to \(phase.next.name)", #selector(skip))
            add(menu, "Stop", #selector(stop))
        case .paused:
            add(menu, "Resume", #selector(resume))
            add(menu, "Stop", #selector(stop))
        case .grace:
            add(menu, "Start \(phase.name) Now", #selector(startNow))
            add(menu, "Stop", #selector(stop))
        }
        menu.addItem(lengthMenu("Focus Length", current: focusMinutes,
                                presets: [15, 20, 25, 30, 45, 50, 60], action: #selector(setFocus(_:))))
        menu.addItem(lengthMenu("Break Length", current: breakMinutes,
                                presets: [3, 5, 10, 15, 20], action: #selector(setBreak(_:))))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    func info(_ menu: NSMenu, _ title: String) {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        menu.addItem(i)
    }

    @discardableResult
    func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        menu.addItem(i)
        return i
    }

    func lengthMenu(_ title: String, current: Int, presets: [Int], action: Selector) -> NSMenuItem {
        let parent = NSMenuItem(title: "\(title): \(current) min", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for m in presets {
            let i = NSMenuItem(title: "\(m) min", action: action, keyEquivalent: "")
            i.target = self
            i.tag = m
            i.state = m == current ? .on : .off
            sub.addItem(i)
        }
        sub.addItem(.separator())
        let custom = NSMenuItem(title: "Custom…", action: action, keyEquivalent: "")
        custom.target = self
        custom.tag = 0
        sub.addItem(custom)
        parent.submenu = sub
        return parent
    }

    // MARK: Helpers

    func mmss(_ t: TimeInterval) -> String {
        let s = Int(max(0, t).rounded(.up))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    func hhmm(_ t: TimeInterval) -> String {
        let m = Int(t) / 60
        return String(format: "%02d:%02d", m / 60, m % 60)
    }

    func save() {
        defaults.set(day.timeIntervalSince1970, forKey: "day")
        defaults.set(workTotal(Date()), forKey: "seconds")
        defaults.set(focusMinutes, forKey: "focusMinutes")
        defaults.set(breakMinutes, forKey: "breakMinutes")
        defaults.set(showPomodoro, forKey: "showPomodoro")
    }
}

// MARK: Gong sound (synthesized once in memory, no sound file needed)

func le<T: FixedWidthInteger>(_ v: T) -> Data {
    withUnsafeBytes(of: v.littleEndian) { Data($0) }
}

func makeGong() -> NSSound? {
    let rate = 44100
    let seconds = 4.0
    let count = Int(Double(rate) * seconds)
    let base = 196.0
    // (frequency ratio, loudness, decay seconds). Slightly inharmonic partials
    // with fast-fading highs give a soft, bowl-like gong.
    let partials: [(Double, Double, Double)] = [
        (1.0, 1.0, 1.6), (2.02, 0.45, 1.1), (2.74, 0.3, 0.8), (4.15, 0.15, 0.5), (5.43, 0.08, 0.35),
    ]
    var samples = [Int16](repeating: 0, count: count)
    for i in 0..<count {
        let t = Double(i) / Double(rate)
        var v = 0.0
        for (ratio, amp, decay) in partials {
            v += amp * exp(-t / decay) * sin(2 * Double.pi * base * ratio * t)
        }
        let envelope = min(1, t / 0.02) * min(1, (seconds - t) / 0.5)
        samples[i] = Int16(max(-1, min(1, v * envelope * 0.2)) * 32767)
    }
    let bytes = UInt32(count * 2)
    var wav = Data("RIFF".utf8)
    wav += le(UInt32(36) + bytes)
    wav += Data("WAVEfmt ".utf8)
    wav += le(UInt32(16)); wav += le(UInt16(1)); wav += le(UInt16(1))
    wav += le(UInt32(rate)); wav += le(UInt32(rate * 2)); wav += le(UInt16(2)); wav += le(UInt16(16))
    wav += Data("data".utf8)
    wav += le(bytes)
    samples.withUnsafeBufferPointer { wav.append(Data(buffer: $0)) }
    return NSSound(data: wav)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no Dock icon
app.run()
