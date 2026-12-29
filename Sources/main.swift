import AppKit
import SwiftUI
import IOKit.pwr_mgt

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var item: NSStatusItem!
    private var window: NSWindow!
    private var model: AwakeModel!
    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AwakeModel()
        model.stateChanged = { [weak self] in self?.updateMenuIcon() }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(toggleWindow)
        item.button?.setAccessibilityLabel("常醒：显示控制面板")
        updateMenuIcon()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 690), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "常醒"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: AwakeView(model: model))
        window.center()
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let menu = NSMenu()
        menu.addItem(withTitle: "显示常醒", action: #selector(showWindow), keyEquivalent: "0").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出常醒", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = menu
        mainMenu.addItem(appItem)
        NSApplication.shared.mainMenu = mainMenu
        showWindow()
        if let index = CommandLine.arguments.firstIndex(of: "--render-preview"), CommandLine.arguments.count > index + 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(2) }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                NSApplication.shared.terminate(nil)
            }
        }
    }
    private func updateMenuIcon() {
        let image = NSImage(systemSymbolName: model.active ? "sun.max.fill" : "sun.max", accessibilityDescription: "常醒")
        image?.isTemplate = true
        item?.button?.image = image
        item?.button?.toolTip = model.active ? "常醒：保持唤醒中，点击控制" : "常醒：已停止，点击开启"
    }
    @objc func toggleWindow() {
        if window.isVisible && NSApplication.shared.isActive { window.orderOut(nil) }
        else { showWindow() }
    }
    @objc func showWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    func applicationDidChangeScreenParameters(_ notification: Notification) { model?.screensChanged() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { model?.requestTermination() ?? .terminateNow }
}

if CommandLine.arguments.contains("--assertion-test") {
    var id: IOPMAssertionID = 0
    let code = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "常醒：短暂功能验证" as CFString, &id)
    guard code == kIOReturnSuccess else { print("FAIL assertion \(code)"); exit(1) }
    let release = IOPMAssertionRelease(id)
    guard release == kIOReturnSuccess else { print("FAIL release \(release)"); exit(1) }
    print("PASS create and release native sleep assertion (id \(id))")
    exit(0)
}
if CommandLine.arguments.contains("--self-test") {
    precondition(shellQuote("hello ' $x") == "'hello '\\'' $x'")
    precondition(appleScriptQuote("a\"b\\c") == "\"a\\\"b\\\\c\"")
    for value in ["hello", "a'b", "a\"b", "$x;`date`", "中文 路径"] {
        let result = runCommand("/bin/sh", ["-c", "printf '%s' " + shellQuote(value)])
        precondition(result.code == 0 && result.output == value)
    }
    print("PASS fixed-command quoting and literal argument roundtrip")
    print("Sleep status available: \(readSleepDisabled() != nil)")
    exit(0)
}
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
