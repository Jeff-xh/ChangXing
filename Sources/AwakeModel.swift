import AppKit
import SwiftUI
import IOKit.pwr_mgt
import IOKit.ps
import ServiceManagement
import Darwin

struct CommandResult { let code: Int32; let output: String }
func runCommand(_ path: String, _ args: [String]) -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return CommandResult(code: -1, output: "无法启动系统工具。") }
    let timeout = DispatchWorkItem {
        if process.isRunning {
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
    // Authorization dialogs must remain open for the user; only ordinary system queries time out.
    if path != "/usr/bin/osascript" { DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout) }
    defer { timeout.cancel() }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return CommandResult(code: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
}
func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
func appleScriptQuote(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") + "\""
}
func readSleepDisabled() -> Bool? {
    let result = runCommand("/usr/bin/pmset", ["-g"])
    for line in result.output.split(separator: "\n") {
        let fields = line.split(whereSeparator: { $0.isWhitespace })
        if fields.count >= 2, fields[0] == "SleepDisabled" {
            if fields[1] == "0" { return false }
            if fields[1] == "1" { return true }
        }
    }
    return nil
}
struct PowerSnapshot {
    var onBattery: Bool
    var percent: Int?
    static func read() -> PowerSnapshot {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return PowerSnapshot(onBattery: true, percent: nil)
        }
        let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        let isBattery = type != kIOPSACPowerValue
        let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for source in sources {
            guard let d = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  let capacity = d[kIOPSCurrentCapacityKey] as? Int,
                  let maxCapacity = d[kIOPSMaxCapacityKey] as? Int, maxCapacity > 0 else { continue }
            return PowerSnapshot(onBattery: isBattery, percent: Int(Double(capacity) / Double(maxCapacity) * 100))
        }
        return PowerSnapshot(onBattery: isBattery, percent: nil)
    }
}
func lidIsClosed() -> Bool {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard service != 0 else { return false }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
}
func screenIsLocked() -> Bool {
    guard let state = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
    return state["CGSSessionScreenIsLocked"] as? Bool == true ||
           state[kCGSessionOnConsoleKey as String] as? Bool == false
}

struct LidControl: Codable {
    let token: String
    let pid: Int
    let heartbeat: Double
    let deadline: Double
    let allowBattery: Bool
    let stop: Bool
}
struct LidStatus: Codable {
    let phase: String
    let message: String
    let changed: Bool
    let original: Int
    let helperPID: Int
    let heartbeat: Double?
}

@MainActor
final class AwakeModel: ObservableObject {
    @Published var active = false
    @Published var busy = false
    @Published var lidEnabled = false
    @Published var keepDisplayOn = true
    @Published var preventIdleLock = true
    @Published private(set) var autoBlackout = true
    @Published private(set) var blackoutCountdown = 0
    @Published var durationMinutes = 0
    @Published var remaining = ""
    @Published var statusTitle = "随时准备保持唤醒"
    @Published var statusDetail = "开启后，下载和其他任务不会因闲置休眠而暂停。"
    @Published var errorMessage: String?
    @Published var launchAtLogin = false
    @Published var startOnLaunch = false
    @Published var allowBattery = false
    @Published var powerDescription = ""
    @Published var systemSleepDisabled = false
    @Published var recoveryNeeded = false
    @Published var lidStatusText = "每次开启需要管理员授权；关闭后恢复原状。"

    private let defaults: UserDefaults
    private let blackout = ScreenBlackout()
    private var blackoutTask: Task<Void, Never>?
    private var displaysAsleep = false
    // The blackout needs a live display. Keep the user's ordinary settings intact.
    var needsDisplay: Bool { autoBlackout || keepDisplayOn || preventIdleLock }
    var needsActivity: Bool { autoBlackout || preventIdleLock }
    private var systemID: IOPMAssertionID = 0
    private var displayID: IOPMAssertionID = 0
    private var activityID: IOPMAssertionID = 0
    private var timer: Timer?
    private var deadline: Date?
    private var lidDirectory: URL?
    private var lidToken = ""
    private var ticks = 0
    private var lastDisplay = true
    private var lastPrevent = true
    private var shuttingDown = false
    private var awaitingAuthorization = false
    private var lastHelperSeenAt = Date()
    var stateChanged: (() -> Void)?
    var lidIsRunning: Bool { lidDirectory != nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        autoBlackout = defaults.object(forKey: "autoBlackout") as? Bool ?? true
        if defaults.object(forKey: "keepDisplayOn") != nil { keepDisplayOn = defaults.bool(forKey: "keepDisplayOn") }
        if defaults.object(forKey: "preventIdleLock") != nil { preventIdleLock = defaults.bool(forKey: "preventIdleLock") }
        allowBattery = defaults.bool(forKey: "allowBattery")
        durationMinutes = defaults.integer(forKey: "durationMinutes")
        startOnLaunch = defaults.bool(forKey: "startOnLaunch")
        launchAtLogin = SMAppService.mainApp.status == .enabled
        lastDisplay = keepDisplayOn
        lastPrevent = preventIdleLock
        refreshSystemStatus()
        timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.willSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.screensDidSleepNotification { self?.displaysAsleep = true }
                    self?.resetBlackout()
                    self?.releaseActivity()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysAsleep = false }
        }
        if startOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, !self.active, !self.shuttingDown else { return }
                self.toggleSession()
            }
        }
    }
    private func refreshSystemStatus() {
        if let value = readSleepDisabled() { systemSleepDisabled = value }
        recoveryNeeded = FileManager.default.fileExists(atPath: "/Library/LaunchDaemons/org.changxing.keepawake.recover.plist") || runCommand("/bin/launchctl", ["print", "system/org.changxing.keepawake.recover"]).code == 0
        let p = PowerSnapshot.read()
        powerDescription = p.onBattery ? "当前使用电池\(p.percent.map { " · \($0)%" } ?? "")" : "当前已连接电源"
    }
    private func createAssertion(_ type: String, name: String) throws -> IOPMAssertionID {
        var id: IOPMAssertionID = 0
        let code = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
        guard code == kIOReturnSuccess else {
            throw NSError(domain: "常醒", code: Int(code), userInfo: [NSLocalizedDescriptionKey: "系统未能开启保持唤醒（\(code)）。"])
        }
        return id
    }
    func toggleSession() {
        guard !busy else { return }
        if active { stopSession() } else { startSession() }
    }
    private func startSession() {
        errorMessage = nil
        let power = PowerSnapshot.read()
        if power.onBattery && (!allowBattery || (power.percent ?? 0) <= 20) {
            errorMessage = allowBattery ? "电池电量不足或暂时无法读取，请连接电源后开启。" : "请连接电源，或打开“允许使用电池”。"
            return
        }
        do {
            systemID = try createAssertion(kIOPMAssertionTypePreventUserIdleSystemSleep, name: "常醒：保持任务运行")
            if needsDisplay {
                displayID = try createAssertion(kIOPMAssertionTypePreventUserIdleDisplaySleep, name: "常醒：保持显示器唤醒")
            }
            deadline = durationMinutes > 0 ? Date().addingTimeInterval(Double(durationMinutes) * 60) : nil
            active = true
            statusTitle = "正在保持唤醒"
            statusDetail = "停止后恢复系统原来的闲置休眠行为。"
            updateRemaining()
            pulseActivity()
            if lidEnabled { beginLidSession() }
            updateBlackout()
            stateChanged?()
        } catch {
            releaseAssertions()
            errorMessage = error.localizedDescription
        }
    }
    private func stopSession(message: String? = nil) {
        releaseAssertions()
        active = false
        deadline = nil
        remaining = ""
        statusTitle = "已停止保持唤醒"
        statusDetail = message ?? "系统将按照原来的设置休眠。"
        if lidDirectory != nil {
            busy = true
            lidStatusText = "正在恢复合盖休眠…"
            if !active { statusDetail = "正在等待系统确认合盖休眠已恢复。" }
            writeControl(stop: true)
        }
        stateChanged?()
    }
    private func releaseActivity() {
        if activityID != 0 { IOPMAssertionRelease(activityID); activityID = 0 }
    }
    private func releaseAssertions() {
        resetBlackout()
        releaseActivity()
        if displayID != 0 { IOPMAssertionRelease(displayID); displayID = 0 }
        if systemID != 0 { IOPMAssertionRelease(systemID); systemID = 0 }
    }
    private func pulseActivity() {
        guard active, needsActivity, !displaysAsleep, !lidIsClosed(), !screenIsLocked() else { releaseActivity(); return }
        let result = IOPMAssertionDeclareUserActivity("常醒：避免闲置" as CFString, kIOPMUserActiveLocal, &activityID)
        if result != kIOReturnSuccess {
            errorMessage = "保持唤醒仍在运行，但系统未接受延缓闲置锁屏请求。"
        }
    }
    func setAutoBlackout(_ enabled: Bool) {
        autoBlackout = enabled
        defaults.set(enabled, forKey: "autoBlackout")
        optionsChanged()
    }
    private var canBlackout: Bool {
        active && autoBlackout && !busy && displayID != 0 && !displaysAsleep && !screenIsLocked()
    }
    func requestManualBlackout() {
        guard blackoutTask == nil, canBlackout else { return }
        let start = ContinuousClock.now
        let delay = 5
        blackoutCountdown = delay
        // Count from the click, independent of the control panel and the two-second idle poll.
        blackoutTask = Task { [weak self] in
            for elapsed in 1...delay {
                do { try await Task.sleep(until: start + .seconds(elapsed), tolerance: .zero, clock: .continuous) }
                catch { return }
                guard !Task.isCancelled, let self else { return }
                self.blackoutCountdown = delay - elapsed
            }
            guard let self else { return }
            self.blackoutTask = nil
            guard self.validateSession() else { return }
            self.updateBlackout(immediately: true)
        }
    }
    func cancelManualBlackout() {
        guard let task = blackoutTask else { return }
        task.cancel()
        blackoutTask = nil
        blackoutCountdown = 0
    }
    private func resetBlackout() {
        cancelManualBlackout()
        blackout.reset()
    }
    private func updateBlackout(immediately: Bool = false) {
        guard canBlackout else { resetBlackout(); return }
        guard blackoutTask == nil else { return }
        blackout.update(immediately: immediately)
    }
    func screensChanged() { blackout.screensChanged() }
    func optionsChanged() {
        if !keepDisplayOn && lastDisplay { preventIdleLock = false }
        if preventIdleLock && !lastPrevent { keepDisplayOn = true }
        lastDisplay = keepDisplayOn
        lastPrevent = preventIdleLock
        defaults.set(keepDisplayOn, forKey: "keepDisplayOn")
        defaults.set(preventIdleLock, forKey: "preventIdleLock")
        defaults.set(allowBattery, forKey: "allowBattery")
        defaults.set(durationMinutes, forKey: "durationMinutes")
        if active {
            if !needsDisplay && displayID != 0 { IOPMAssertionRelease(displayID); displayID = 0 }
            if needsDisplay && displayID == 0 {
                do { displayID = try createAssertion(kIOPMAssertionTypePreventUserIdleDisplaySleep, name: "常醒：保持显示器唤醒") }
                catch { errorMessage = error.localizedDescription }
            }
            pulseActivity()
            tick()
        }
    }
    func setLid(_ enabled: Bool) {
        guard !busy else { return }
        lidEnabled = enabled
        if active && enabled { beginLidSession() }
        if !enabled, lidDirectory != nil {
            busy = true
            lidStatusText = "正在恢复合盖休眠…"
            if !active { statusDetail = "正在等待系统确认合盖休眠已恢复。" }
            writeControl(stop: true)
        }
    }
    private func writeControl(stop: Bool = false) {
        guard let dir = lidDirectory else { return }
        let control = LidControl(token: lidToken, pid: Int(getpid()), heartbeat: Date().timeIntervalSince1970,
                                 deadline: deadline?.timeIntervalSince1970 ?? 0, allowBattery: allowBattery, stop: stop)
        do {
            let data = try JSONEncoder().encode(control)
            try data.write(to: dir.appendingPathComponent("control.json"), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dir.appendingPathComponent("control.json").path)
        } catch { errorMessage = "无法更新合盖状态。请保持开盖，等待常醒确认已恢复休眠。" }
    }
    private func beginLidSession() {
        guard lidDirectory == nil else { return }
        if readSleepDisabled() == true {
            lidEnabled = false
            systemSleepDisabled = true
            lidStatusText = "系统已禁止休眠。"
            errorMessage = "合盖模式未开启。请先检查其他防休眠工具，确认不再需要它们的设置后再点击“恢复正常休眠”。"
            return
        }
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("changxing-" + UUID().uuidString)
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { errorMessage = "暂时无法开启合盖模式。请保持开盖，重新打开常醒后再试。"; lidEnabled = false; return }
        lidDirectory = directory
        lidToken = UUID().uuidString
        writeControl()
        busy = true
        lidStatusText = "等待系统授权，请在弹窗中确认。"
        awaitingAuthorization = true
        authorizeHelper(arguments: ["--session", directory.path, String(getpid()), String(getuid()), lidToken]) { [weak self] result in
            guard let self else { return }
            self.awaitingAuthorization = false
            self.lastHelperSeenAt = Date()
            if result.code != 0 {
                self.errorMessage = self.helperError(result, restoring: false)
                self.lidEnabled = false
                self.busy = false
                self.cleanupSessionDirectory()
                self.lidStatusText = "合盖模式未开启。"
            } else {
                self.lidStatusText = "正在确认系统设置…"
                self.waitForHelperStart(attempt: 0)
            }
        }
    }
    private static let missingHelperMessage = "缺少合盖辅助程序，请重新安装常醒。"
    // Authorization output can contain local paths or command arguments.
    private func helperError(_ result: CommandResult, restoring: Bool) -> String {
        if result.output == Self.missingHelperMessage { return Self.missingHelperMessage }
        if result.output.contains("-128") {
            return restoring ? "已取消授权，尚未确认休眠设置是否恢复。" : "已取消合盖模式授权，仍可使用普通保持唤醒。"
        }
        return restoring ? "未能确认休眠已恢复。请保持开盖，检查其他防休眠工具后重试。"
                         : "合盖模式未开启。请保持开盖，确认已完成管理员授权后重试。"
    }
    private func authorizeHelper(arguments: [String], completion: @escaping (CommandResult) -> Void) {
        guard let helper = Bundle.main.url(forResource: "LidHelper", withExtension: nil) else {
            completion(CommandResult(code: -1, output: Self.missingHelperMessage)); return
        }
        let command = ([helper.path] + arguments).map(shellQuote).joined(separator: " ")
        // Session helper is an explicitly authorized, temporary watchdog, not a passwordless service.
        let background = arguments.first == "--session" ? " </dev/null >/dev/null 2>&1 &" : ""
        let prompt = arguments.first == "--session"
            ? "常醒需要临时更改休眠设置，并在意外重启后尝试恢复。"
            : "常醒需要将系统休眠设置恢复到正常状态。"
        let script = "do shell script " + appleScriptQuote(command + background) + " with administrator privileges with prompt " + appleScriptQuote(prompt)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = runCommand("/usr/bin/osascript", ["-e", script])
            DispatchQueue.main.async { completion(result) }
        }
    }
    private func waitForHelperStart(attempt: Int) {
        guard lidDirectory != nil else { return }
        pollHelper()
        if !busy { return }
        if attempt >= 20 {
            writeControl(stop: true)
            busy = false
            lidEnabled = false
            errorMessage = "无法确认合盖模式是否开启。请保持开盖，检查面板中的休眠状态。"
            lidStatusText = "无法确认合盖状态。"
            cleanupSessionDirectory()
            refreshSystemStatus()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForHelperStart(attempt: attempt + 1) }
    }
    private func pollHelper() {
        guard let dir = lidDirectory, !awaitingAuthorization else { return }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("status.json")),
              let status = try? JSONDecoder().decode(LidStatus.self, from: data) else {
            if Date().timeIntervalSince(lastHelperSeenAt) > 15 { helperLost() }
            return
        }
        if let heartbeat = status.heartbeat {
            guard Date().timeIntervalSince1970 - heartbeat <= 15, heartbeat - Date().timeIntervalSince1970 < 5 else {
                helperLost(); return
            }
            lastHelperSeenAt = Date(timeIntervalSince1970: heartbeat)
        } else { helperLost(); return }
        if status.phase == "active" {
            if readSleepDisabled() == true {
                systemSleepDisabled = true
                if active && lidEnabled {
                    busy = false
                    lidStatusText = "已开启 · 系统已确认禁止休眠"
                    statusDetail = "普通保持唤醒与合盖模式均已开启。"
                }
            } else {
                errorMessage = "合盖设置已被系统或其他程序改变，请重新开启。"
                setLid(false)
            }
        } else if status.phase == "stopped" || status.phase == "error" {
            let isError = status.phase == "error"
            busy = false
            lidEnabled = false
            lidStatusText = isError ? "合盖模式需要处理。" : "已恢复原来的合盖休眠设置。"
            if isError { errorMessage = status.message; statusDetail = "请保持开盖，并查看下方提示。" }
            else { statusDetail = active ? "合盖模式已结束，普通保持唤醒仍在运行。" : "已确认恢复原来的合盖休眠设置。" }
            cleanupSessionDirectory()
            refreshSystemStatus()
            if shuttingDown {
                if isError && systemSleepDisabled {
                    shuttingDown = false
                    NSApplication.shared.reply(toApplicationShouldTerminate: false)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                } else { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
            }
        }
    }
    private func helperLost() {
        busy = false
        lidEnabled = false
        errorMessage = "无法确认休眠已恢复。请保持开盖，检查其他防休眠工具后再尝试恢复正常休眠。"
        lidStatusText = "请检查休眠设置"
        writeControl(stop: true)
        cleanupSessionDirectory()
        refreshSystemStatus()
        if shuttingDown { NSApplication.shared.reply(toApplicationShouldTerminate: false); shuttingDown = false }
    }
    private func cleanupSessionDirectory() {
        if let dir = lidDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
        lidDirectory = nil
        lidToken = ""
    }
    private func updateRemaining() {
        guard active else { return }
        if let d = deadline {
            let seconds = max(0, Int(d.timeIntervalSinceNow))
            remaining = String(format: "剩余 %02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
        } else { remaining = "不限时 · 可随时停止" }
    }
    private func tick() {
        ticks += 1
        if ticks % 5 == 0 { refreshSystemStatus() }
        if lidDirectory != nil {
            writeControl(stop: !active || !lidEnabled || shuttingDown)
            pollHelper()
        }
        guard validateSession() else { return }
        updateRemaining()
        if ticks % 10 == 0 { pulseActivity() }
        updateBlackout()
    }
    private func validateSession() -> Bool {
        guard active else { return false }
        let p = PowerSnapshot.read()
        if p.onBattery && (!allowBattery || (p.percent ?? 0) <= 20) {
            stopSession(message: "已因电源条件变化停止。连接电源后可重新开启。")
            return false
        }
        if ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical {
            stopSession(message: "系统温度较高，已停止保持唤醒。")
            return false
        }
        if let d = deadline, d <= Date() { stopSession(message: "设定时间已到，已停止保持唤醒。"); return false }
        return true
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            if enabled && !launchAtLogin {
                errorMessage = "请在系统设置的“登录项与扩展”中允许常醒。"
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            errorMessage = "无法更改登录启动设置。请在系统设置中检查登录项。"
        }
    }
    func setStartOnLaunch(_ enabled: Bool) {
        startOnLaunch = enabled
        defaults.set(enabled, forKey: "startOnLaunch")
    }
    func openLockSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension")!)
    }
    func restoreSleep() {
        guard !busy else { return }
        if lidDirectory != nil { setLid(false); return }
        let alert = NSAlert()
        alert.messageText = "恢复系统正常休眠？"
        alert.informativeText = "这会关闭系统已有的“禁止休眠”设置，可能也会影响其他防休眠软件。你的锁屏密码设置不会改变。"
        alert.addButton(withTitle: "恢复正常休眠")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        busy = true
        authorizeHelper(arguments: ["--restore"]) { [weak self] result in
            guard let self else { return }
            self.busy = false
            self.refreshSystemStatus()
            if result.code != 0 || self.systemSleepDisabled { self.errorMessage = self.helperError(result, restoring: true) }
            else { self.errorMessage = nil; self.lidStatusText = "系统已恢复正常休眠，可开启合盖模式。" }
        }
    }
    func requestTermination() -> NSApplication.TerminateReply {
        shuttingDown = true
        releaseAssertions()
        active = false
        if lidDirectory != nil {
            writeControl(stop: true)
            checkTerminationRecovery()
            return .terminateLater
        }
        return .terminateNow
    }
    private func checkTerminationRecovery() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.shuttingDown, self.lidDirectory != nil else { return }
            if readSleepDisabled() == false {
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
                return
            }
            let alert = NSAlert()
            alert.messageText = "尚未确认休眠已恢复"
            alert.informativeText = "建议继续等待。立即退出后，Mac可能仍无法休眠。可重新打开常醒，检查休眠状态。"
            alert.addButton(withTitle: "继续等待")
            alert.addButton(withTitle: "仍然退出")
            if alert.runModal() == .alertSecondButtonReturn { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
            else { self.checkTerminationRecovery() }
        }
    }
    func stopAndQuit() { NSApplication.shared.terminate(nil) }
}
