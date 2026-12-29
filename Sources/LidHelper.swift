import Foundation
import Darwin
import IOKit.ps

// This executable is launched only through macOS's administrator authorization dialog.
// It accepts no command names, executable paths, or shell text from the GUI.
private let recoveryLabel = "org.changxing.keepawake.recover"
private let recoveryPath = "/Library/LaunchDaemons/org.changxing.keepawake.recover.plist"
private let lockPath = "/private/var/run/org.changxing.keepawake.lid.lock"
private let maximumControlSize = 8_192
nonisolated(unsafe) private var terminatingSignal: Int32 = 0

private let recoveryScript = #"""
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH
LC_ALL=C
export LC_ALL
attempt=0
while [ "$attempt" -lt 60 ]; do
    /usr/bin/pmset disablesleep 0
    state=$(/usr/bin/pmset -g | /usr/bin/awk '$1 == "SleepDisabled" && ($2 == "0" || $2 == "1") { print $2; exit }')
    if [ "$state" = "0" ]; then
        /bin/rm -f /Library/LaunchDaemons/org.changxing.keepawake.recover.plist
        exit 0
    fi
    attempt=$((attempt + 1))
    /bin/sleep 2
done
exit 1
"""#

private struct HelperFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private struct Control: Codable {
    var token: String
    var pid: Int
    var heartbeat: Double
    var deadline: Double
    var allowBattery: Bool
    var stop: Bool
}

private struct Status: Codable {
    let phase: String
    let message: String
    let changed: Bool
    let original: Int
    let helperPID: Int
    let heartbeat: Double
}

private struct PowerState {
    let onBattery: Bool
    let batteryPercent: Int?
}

private struct CommandResult {
    let status: Int32
    let output: String
}

private func fixedCommand(_ path: String, _ arguments: [String]) throws -> CommandResult {
    // Call sites below use only fixed Apple executable paths and allowlisted arguments.
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = arguments
    task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = pipe
    try task.run()
    let timeout = DispatchWorkItem {
        if task.isRunning {
            task.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
            }
        }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
    defer { timeout.cancel() }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return CommandResult(status: task.terminationStatus, output: String(decoding: data, as: UTF8.self))
}

private func sleepDisabled(from text: String) throws -> Int {
    let values = text.split(whereSeparator: \.isNewline).compactMap { line -> Int? in
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == "SleepDisabled", fields[1] == "0" || fields[1] == "1" else { return nil }
        return Int(fields[1])
    }
    guard values.count == 1, let value = values.first else {
        throw HelperFailure("无法确认系统休眠状态，已停止更改。")
    }
    return value
}

private func readSleepDisabled() throws -> Int {
    let result = try fixedCommand("/usr/bin/pmset", ["-g"])
    guard result.status == 0 else { throw HelperFailure("读取系统休眠状态失败。") }
    return try sleepDisabled(from: result.output)
}

private func setSleepDisabled(_ value: Int) throws {
    guard value == 0 || value == 1 else { throw HelperFailure("无效的休眠状态。") }
    _ = try fixedCommand("/usr/bin/pmset", ["disablesleep", value == 1 ? "1" : "0"])
    // pmset can exit zero after a write failure. A fresh read, not its exit code, is authoritative.
    guard try readSleepDisabled() == value else {
        throw HelperFailure(value == 1 ? "系统未确认合盖模式生效。" : "系统未确认恢复休眠，请使用“恢复正常休眠”。")
    }
}

private func readPower() -> PowerState? {
    guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let provider = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? else { return nil }
    let onBattery = provider == kIOPSBatteryPowerValue
    guard let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
        return onBattery ? nil : PowerState(onBattery: false, batteryPercent: nil)
    }
    var percentage: Int?
    for source in list {
        guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
              description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              let current = description[kIOPSCurrentCapacityKey] as? Int,
              let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
        percentage = min(100, max(0, current * 100 / maximum))
        break
    }
    return PowerState(onBattery: onBattery, batteryPercent: percentage)
}

private func ownerOfProcess(_ pid: pid_t) -> uid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    let result = mib.withUnsafeMutableBufferPointer { pointer in
        sysctl(pointer.baseAddress, u_int(pointer.count), &info, &size, nil, 0)
    }
    guard result == 0, size == MemoryLayout<kinfo_proc>.size else { return nil }
    return info.kp_eproc.e_ucred.cr_uid
}

private func stopReason(_ control: Control, expectedToken: String, expectedPID: Int,
                        now: Double, processAlive: Bool, power: PowerState?, thermalSerious: Bool) -> String? {
    guard control.token == expectedToken, control.pid == expectedPID else { return "控制信息不匹配，已停止合盖模式。" }
    guard control.heartbeat.isFinite, control.deadline.isFinite, control.deadline >= 0 else { return "控制信息无效，已停止合盖模式。" }
    guard now - control.heartbeat <= 30, control.heartbeat - now <= 5 else { return "程序响应中断，已停止合盖模式。" }
    guard processAlive else { return "主程序已退出，已停止合盖模式。" }
    if control.stop { return "合盖模式已关闭。" }
    if control.deadline > 0, now >= control.deadline { return "设定时间已到，合盖模式已关闭。" }
    if thermalSerious { return "电脑温度较高，已停止合盖模式。" }
    guard let power else { return "无法确认供电情况，已停止合盖模式。" }
    if power.onBattery {
        if !control.allowBattery { return "电源已断开，合盖模式已关闭。" }
        guard let percentage = power.batteryPercent else { return "无法读取电池电量，已停止合盖模式。" }
        if percentage <= 20 { return "电量已降至20%或以下，合盖模式已关闭。" }
    }
    return nil
}

private func validateOriginal(_ value: Int) throws {
    guard value == 0 else {
        throw HelperFailure("系统已由其他设置禁止休眠，请先恢复正常休眠再启用。")
    }
}

private func checkedStat(_ fd: Int32, owner: uid_t, regular: Bool, privateMode: Bool = false) throws -> stat {
    var value = stat()
    guard fstat(fd, &value) == 0, value.st_uid == owner else { throw HelperFailure("文件所有者检查失败。") }
    if regular {
        guard (value.st_mode & S_IFMT) == S_IFREG, value.st_nlink == 1 else { throw HelperFailure("文件类型检查失败。") }
    } else {
        guard (value.st_mode & S_IFMT) == S_IFDIR else { throw HelperFailure("会话目录检查失败。") }
    }
    guard value.st_mode & 0o022 == 0 else { throw HelperFailure("文件权限不安全。") }
    if privateMode, value.st_mode & 0o077 != 0 { throw HelperFailure("会话目录必须仅本人可访问。") }
    return value
}

private func readBytes(_ fd: Int32, limit: Int) throws -> Data {
    guard lseek(fd, 0, SEEK_SET) >= 0 else { throw HelperFailure("无法读取状态文件。") }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 2_048)
    while true {
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            throw HelperFailure("读取状态文件失败。")
        }
        result.append(contentsOf: buffer.prefix(count))
        guard result.count <= limit else { throw HelperFailure("状态文件超出大小限制。") }
    }
    return result
}

private func writeBytes(_ data: Data, to fd: Int32) throws {
    guard ftruncate(fd, 0) == 0, lseek(fd, 0, SEEK_SET) >= 0 else { throw HelperFailure("写入状态文件失败。") }
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
            if count < 0 {
                if errno == EINTR { continue }
                throw HelperFailure("写入状态文件失败。")
            }
            guard count > 0 else { throw HelperFailure("写入状态文件失败。") }
            offset += count
        }
    }
    guard fsync(fd) == 0 else { throw HelperFailure("保存状态文件失败。") }
}

private final class SessionFiles {
    let directoryFD: Int32
    let statusFD: Int32
    let userID: uid_t
    init(path: String, uid: uid_t) throws {
        userID = uid
        let directory = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw HelperFailure("无法打开安全会话目录。") }
        do { _ = try checkedStat(directory, owner: uid, regular: false, privateMode: true) }
        catch { Darwin.close(directory); throw error }
        // Keep this descriptor for the entire session; never follow a GUI-controlled output path as root.
        let output = openat(directory, "status.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard output >= 0 else { Darwin.close(directory); throw HelperFailure("无法创建合盖状态文件。") }
        do {
            guard fchmod(output, 0o644) == 0 else { throw HelperFailure("无法设置合盖状态读取权限。") }
            _ = try checkedStat(output, owner: 0, regular: true)
        }
        catch { Darwin.close(output); Darwin.close(directory); throw error }
        directoryFD = directory
        statusFD = output
    }
    deinit { Darwin.close(statusFD); Darwin.close(directoryFD) }
    func control() throws -> Control {
        let fd = openat(directoryFD, "control.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw HelperFailure("无法读取主程序状态。") }
        defer { Darwin.close(fd) }
        let info = try checkedStat(fd, owner: userID, regular: true)
        guard info.st_size > 0, info.st_size <= maximumControlSize else { throw HelperFailure("主程序状态格式无效。") }
        return try JSONDecoder().decode(Control.self, from: readBytes(fd, limit: maximumControlSize))
    }
    func report(_ phase: String, _ message: String, changed: Bool, original: Int) throws {
        let status = Status(phase: phase, message: message, changed: changed, original: original, helperPID: Int(getpid()), heartbeat: Date().timeIntervalSince1970)
        try writeBytes(JSONEncoder().encode(status), to: statusFD)
    }
}

private final class SystemLock {
    let fd: Int32
    init() throws {
        let descriptor = Darwin.open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw HelperFailure("无法取得合盖模式控制权。") }
        do { _ = try checkedStat(descriptor, owner: 0, regular: true, privateMode: true) }
        catch { Darwin.close(descriptor); throw error }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw HelperFailure("另一个合盖会话仍在运行，请先停止后重试。")
        }
        fd = descriptor
    }
    deinit { flock(fd, LOCK_UN); Darwin.close(fd) }
}

private func recoveryDictionary() -> [String: Any] {
    ["Label": recoveryLabel,
     "ProgramArguments": ["/bin/sh", "-c", recoveryScript],
     "RunAtLoad": true,
     "KeepAlive": ["SuccessfulExit": false],
     "ThrottleInterval": 30]
}

private func hasRecoveryFile() throws -> Bool {
    var entry = stat()
    if lstat(recoveryPath, &entry) != 0 {
        if errno == ENOENT { return false }
        throw HelperFailure("无法检查休眠恢复记录。")
    }
    let fd = Darwin.open(recoveryPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw HelperFailure("无法确认原来的休眠设置。请先退出常醒，重启Mac后再试。") }
    defer { Darwin.close(fd) }
    _ = try checkedStat(fd, owner: 0, regular: true)
    let data = try readBytes(fd, limit: 16_384)
    let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
    guard let dictionary = object as? [String: Any], NSDictionary(dictionary: dictionary).isEqual(to: recoveryDictionary()) else {
        throw HelperFailure("请先在旧版常醒中停止合盖模式，确认恢复休眠后再试。")
    }
    return true
}

private func createRecoveryFile() throws {
    let parent = Darwin.open("/Library/LaunchDaemons", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw HelperFailure("无法打开系统恢复目录。") }
    defer { Darwin.close(parent) }
    _ = try checkedStat(parent, owner: 0, regular: false)
    let fd = openat(parent, "org.changxing.keepawake.recover.plist", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw HelperFailure("无法设置自动恢复，合盖模式未开启。") }
    do {
        _ = try checkedStat(fd, owner: 0, regular: true)
        let data = try PropertyListSerialization.data(fromPropertyList: recoveryDictionary(), format: .xml, options: 0)
        try writeBytes(data, to: fd)
        Darwin.close(fd)
        _ = fsync(parent)
    } catch {
        Darwin.close(fd)
        // No setting has been changed yet. Remove our newly created incomplete file.
        _ = unlinkat(parent, "org.changxing.keepawake.recover.plist", 0)
        throw error
    }
}

private func removeRecoveryFile() throws {
    if try hasRecoveryFile() {
        guard unlink(recoveryPath) == 0 else { throw HelperFailure("系统已允许休眠。请重启Mac，检查是否仍有恢复提示。") }
    }
}

private func recoveryJobLoaded() throws -> Bool {
    let result = try fixedCommand("/bin/launchctl", ["print", "system/" + recoveryLabel])
    return result.status == 0
}

private func runRestore() throws {
    let systemLock = try SystemLock()
    defer { withExtendedLifetime(systemLock) {} }
    _ = try hasRecoveryFile() // Refuse to touch an unexpected file at our fixed recovery path.
    if try recoveryJobLoaded() {
        _ = try fixedCommand("/bin/launchctl", ["bootout", "system/" + recoveryLabel])
        guard try !recoveryJobLoaded() else { throw HelperFailure("系统恢复任务仍在运行，请稍后重试。") }
    }
    try setSleepDisabled(0)
    try removeRecoveryFile()
    print("正常休眠已恢复。")
}

private func runSession(path: String, pid: pid_t, uid: uid_t, token: String) throws {
    let files = try SessionFiles(path: path, uid: uid)
    var original = -1
    var mayHaveChanged = false
    var activeConfirmed = false
    var retainedLock: SystemLock?
    defer { withExtendedLifetime(retainedLock) {} }
    do {
        try files.report("starting", "正在确认系统状态…", changed: false, original: original)
        retainedLock = try SystemLock()
        guard try !recoveryJobLoaded() else {
            throw HelperFailure("上次的休眠设置尚未恢复。请先检查其他防休眠工具，再点击“恢复正常休眠”。")
        }
        original = try readSleepDisabled()
        try validateOriginal(original)
        if try hasRecoveryFile() { try removeRecoveryFile() }
        let initial = try files.control()
        if let reason = stopReason(initial, expectedToken: token, expectedPID: Int(pid), now: Date().timeIntervalSince1970,
                                   processAlive: kill(pid, 0) == 0 && ownerOfProcess(pid) == uid,
                                   power: readPower(), thermalSerious: ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical) {
            throw HelperFailure(reason)
        }
        try createRecoveryFile()
        // Set before writing: a write can partially succeed or be followed by a readback failure.
        mayHaveChanged = true
        try setSleepDisabled(1)
        activeConfirmed = true
        try files.report("active", "合盖继续运行已开启。", changed: true, original: original)
        var reason = "合盖模式已关闭。"
        while true {
            if terminatingSignal != 0 { reason = "辅助程序正在退出，已恢复休眠。"; break }
            let control = try files.control()
            if let cause = stopReason(control, expectedToken: token, expectedPID: Int(pid), now: Date().timeIntervalSince1970,
                                      processAlive: kill(pid, 0) == 0 && ownerOfProcess(pid) == uid,
                                      power: readPower(), thermalSerious: ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical) {
                reason = cause; break
            }
            guard try readSleepDisabled() == 1 else {
                reason = "系统休眠设置已被更改，合盖模式已停止。"; break
            }
            try files.report("active", "合盖继续运行已开启。", changed: true, original: original)
            Thread.sleep(forTimeInterval: 2)
        }
        try setSleepDisabled(0)
        mayHaveChanged = false
        try removeRecoveryFile()
        try files.report("stopped", reason, changed: false, original: original)
    } catch {
        var message = (error as? HelperFailure)?.description ?? "常醒无法更新合盖状态。请保持开盖，检查休眠设置。"
        if mayHaveChanged {
            do {
                try setSleepDisabled(0)
                mayHaveChanged = false
                try removeRecoveryFile()
                message += " 已恢复正常休眠。"
            } catch {
                message += " 尚未确认休眠已恢复。请保持开盖，检查休眠设置后重试。"
            }
        }
        try? files.report("error", message, changed: mayHaveChanged, original: original)
        if activeConfirmed && !mayHaveChanged { return }
        throw HelperFailure(message)
    }
}

private func selfTest() throws {
    var tests = 0
    func expect(_ value: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try value() else { throw HelperFailure("Self-test failed: " + description) }
        tests += 1
    }
    let now = 1_000.0
    let token = UUID().uuidString
    let good = Control(token: token, pid: 123, heartbeat: now, deadline: 0, allowBattery: false, stop: false)
    let ac = PowerState(onBattery: false, batteryPercent: 100)
    func reason(_ control: Control, alive: Bool = true, power: PowerState? = ac, hot: Bool = false) -> String? {
        stopReason(control, expectedToken: token, expectedPID: 123, now: now, processAlive: alive, power: power, thermalSerious: hot)
    }
    try expect(reason(good) == nil, "valid session")
    var value = good; value.heartbeat = now - 31
    try expect(reason(value) != nil, "expired heartbeat")
    value = good; value.token = UUID().uuidString
    try expect(reason(value) != nil, "wrong token")
    value = good; value.stop = true
    try expect(reason(value) != nil, "stop")
    value = good; value.deadline = now - 1
    try expect(reason(value) != nil, "deadline")
    try expect(reason(good, alive: false) != nil, "GUI exited")
    try expect(reason(good, power: PowerState(onBattery: true, batteryPercent: 90)) != nil, "AC-only mode")
    value = good; value.allowBattery = true
    try expect(reason(value, power: PowerState(onBattery: true, batteryPercent: 21)) == nil, "battery permitted")
    try expect(reason(value, power: PowerState(onBattery: true, batteryPercent: 20)) != nil, "low battery")
    try expect(reason(value, power: nil) != nil, "missing power information")
    try expect(reason(value, hot: true) != nil, "thermal cutoff")
    try expect(try sleepDisabled(from: "System-wide power settings:\n SleepDisabled\t1\n") == 1, "state parsing")
    do { _ = try sleepDisabled(from: "SleepDisabled 0\nSleepDisabled 1\n"); throw HelperFailure("ambiguous state accepted") }
    catch let error as HelperFailure { try expect(error.description != "ambiguous state accepted", "ambiguous state refused") }
    do { try validateOriginal(1); throw HelperFailure("external setting accepted") }
    catch let error as HelperFailure { try expect(error.description != "external setting accepted", "external setting not changed") }
    let encoded = try PropertyListSerialization.data(fromPropertyList: recoveryDictionary(), format: .xml, options: 0)
    let decoded = try PropertyListSerialization.propertyList(from: encoded, options: [], format: nil) as! [String: Any]
    try expect(NSDictionary(dictionary: decoded).isEqual(to: recoveryDictionary()), "recovery schema")
    // Verify the important descriptor protection without creating or changing system files.
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("changxing-helper-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("target")
    try Data("untouched".utf8).write(to: target)
    let link = directory.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let fd = Darwin.open(link.path, O_WRONLY | O_NOFOLLOW)
    if fd >= 0 { Darwin.close(fd) }
    try expect(fd == -1, "symlink output refused")
    try expect(try String(contentsOf: target, encoding: .utf8) == "untouched", "target remains unchanged")
    print("LidHelper self-test: \(tests) passed. No system settings changed.")
}

private func main() -> Int32 {
    do {
        let arguments = CommandLine.arguments
        if arguments.count == 2, arguments[1] == "--self-test" { try selfTest(); return 0 }
        guard geteuid() == 0 else { throw HelperFailure("合盖模式需要通过系统授权窗口获得管理员权限。") }
        signal(SIGTERM) { terminatingSignal = $0 }
        signal(SIGINT) { terminatingSignal = $0 }
        signal(SIGHUP) { terminatingSignal = $0 }
        if arguments.count == 2, arguments[1] == "--restore" { try runRestore(); return 0 }
        guard arguments.count == 6, arguments[1] == "--session",
              arguments[2].hasPrefix("/"), !arguments[2].contains("\0"),
              let pid = Int32(arguments[3]), pid > 1,
              let uid = UInt32(arguments[4]), uid > 0,
              UUID(uuidString: arguments[5]) != nil else { throw HelperFailure("辅助程序启动参数无效。") }
        try runSession(path: arguments[2], pid: pid, uid: uid, token: arguments[5])
        return 0
    } catch {
        let message = (error as? HelperFailure)?.description ?? "常醒未能完成操作，请检查休眠设置。"
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return 1
    }
}

exit(main())
