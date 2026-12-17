// ScreenTime.swift - menu bar clock of how long the screen has been awake
// and unlocked today. Resets at midnight. Starts itself at login.
// Build: swiftc -O ScreenTime.swift -o ScreenTime
// Run once: ./ScreenTime &   (after that, macOS starts it at every login)
import Cocoa

class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let defaults = UserDefaults.standard
    var day = Calendar.current.startOfDay(for: Date())
    var banked: TimeInterval = 0      // seconds already counted today
    var countingSince: Date? = Date() // nil while not counting
    var displayOn = true
    var locked = false

    func applicationDidFinishLaunching(_ n: Notification) {
        // Restore today's count if the app was restarted.
        if defaults.double(forKey: "day") == day.timeIntervalSince1970 {
            banked = defaults.double(forKey: "seconds")
        }
        installLoginItem()

        let menu = NSMenu()
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
        item.button?.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

        // Display sleep / wake, and whole-Mac sleep / wake.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            ws.addObserver(self, selector: #selector(displayDidSleep), name: name, object: nil)
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            ws.addObserver(self, selector: #selector(displayDidWake), name: name, object: nil)
        }

        // Screen lock / unlock.
        let dist = DistributedNotificationCenter.default()
        dist.addObserver(self, selector: #selector(didLock),
                         name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        dist.addObserver(self, selector: #selector(didUnlock),
                         name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)

        let timer = Timer.scheduledTimer(timeInterval: 20, target: self,
                                         selector: #selector(update), userInfo: nil, repeats: true)
        timer.tolerance = 5   // let macOS batch wakeups, saves energy
        update()
    }

    // Write ~/Library/LaunchAgents/com.user.screentime.plist so launchd
    // starts this binary at login. Rewritten only if the path changed.
    func installLoginItem() {
        guard let exe = Bundle.main.executablePath else { return }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
        let file = dir.appendingPathComponent("com.user.screentime.plist")
        let plist: [String: Any] = [
            "Label": "com.user.screentime",
            "ProgramArguments": [exe],
            "RunAtLoad": true,
        ]
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0) else { return }
        if (try? Data(contentsOf: file)) == data { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: file)
    }

    @objc func displayDidSleep() { displayOn = false; refresh() }
    @objc func displayDidWake()  { displayOn = true;  refresh() }
    @objc func didLock()         { locked = true;     refresh() }
    @objc func didUnlock()       { locked = false;    refresh() }

    // Count only when display is on AND screen is unlocked.
    func refresh() {
        rollover()
        let shouldCount = displayOn && !locked
        if shouldCount && countingSince == nil {
            countingSince = Date()
        } else if !shouldCount, let start = countingSince {
            banked += Date().timeIntervalSince(start)
            countingSince = nil
        }
        update()
    }

    // New day? Start over from zero (from midnight if currently counting).
    func rollover() {
        let today = Calendar.current.startOfDay(for: Date())
        guard today != day else { return }
        day = today
        banked = 0
        if countingSince != nil { countingSince = today }
    }

    @objc func update() {
        rollover()
        let total = banked + (countingSince.map { Date().timeIntervalSince($0) } ?? 0)
        let minutes = Int(total) / 60
        item.button?.title = String(format: "%02d:%02d", minutes / 60, minutes % 60)
        defaults.set(day.timeIntervalSince1970, forKey: "day")
        defaults.set(total, forKey: "seconds")
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // no Dock icon
app.run()
