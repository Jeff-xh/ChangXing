import AppKit

/// Run separately on an unlocked Mac connected to power. Briefly displays real black panels.
@main
struct ManualBlackoutTests {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let name = "org.changxing.keepawake.test." + UUID().uuidString
        let preferences = UserDefaults(suiteName: name)!
        preferences.set(false, forKey: "startOnLaunch")
        preferences.set(false, forKey: "allowBattery")
        let model = AwakeModel(defaults: preferences)
        defer {
            if model.active { model.toggleSession() }
            preferences.removePersistentDomain(forName: name)
        }
        func covers() -> [NSWindow] { app.windows.filter { $0.isVisible && $0.level == .screenSaver } }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        model.requestManualBlackout()
        precondition(model.blackoutCountdown == 0)
        model.toggleSession()
        precondition(model.active && !screenIsLocked(), "Test requires an unlocked Mac on AC power")

        model.requestManualBlackout()
        precondition(model.blackoutCountdown == 5)
        wait(0.1)
        model.cancelManualBlackout()
        precondition(model.blackoutCountdown == 0)
        model.requestManualBlackout()
        model.setAutoBlackout(false)
        precondition(model.blackoutCountdown == 0)
        model.setAutoBlackout(true)
        model.requestManualBlackout()
        model.toggleSession()
        precondition(model.blackoutCountdown == 0)
        model.toggleSession()
        wait(5.15)
        precondition(model.active && model.blackoutCountdown == 0 && covers().isEmpty)
        print("PASS: cancel, disable, stop and restart leave no scheduled blackout")

        // Even if the test fails to dismiss the panels, do not leave a black screen.
        DispatchQueue.global().asyncAfter(deadline: .now() + 7) { _exit(2) }
        let start = ProcessInfo.processInfo.systemUptime
        model.requestManualBlackout()
        var values: [Int] = []
        while covers().isEmpty && ProcessInfo.processInfo.systemUptime - start < 6 {
            if values.last != model.blackoutCountdown { values.append(model.blackoutCountdown) }
            wait(0.005)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let panels = covers()
        let unlocked = !screenIsLocked()
        let count = NSScreen.screens.count
        if let panel = panels.first {
            let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
            panel.sendEvent(key)
        }
        print("Countdown: \(values), visible after \(elapsed)s, \(panels.count) screens")
        precondition(values == [5, 4, 3, 2, 1] && elapsed >= 5 && elapsed < 5.5)
        precondition(count > 0 && panels.count == count && unlocked)
        precondition(covers().isEmpty && model.active && model.blackoutCountdown == 0)
        print("PASS: delayed blackout, local key dismissal and continued wakefulness")
    }
}
