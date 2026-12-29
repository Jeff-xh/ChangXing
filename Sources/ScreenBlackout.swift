import AppKit

/// Both the current session and the time since the last input must reach the limit.
struct BlackoutSchedule {
    static let delay: TimeInterval = 20 * 60
    private var armedAt: TimeInterval?
    private var coveredAt: TimeInterval?

    mutating func shouldCover(now: TimeInterval, idle: TimeInterval, immediately: Bool = false) -> Bool {
        guard idle.isFinite, idle >= 0 else { self = Self(); return false }
        if let coveredAt {
            // An input after presentation also wakes a panel that lost keyboard focus.
            if now - coveredAt > idle + 0.05 { self = Self(); return false }
            return true
        }
        let start = armedAt ?? now
        armedAt = start
        guard immediately || min(idle, now - start) >= Self.delay else { return false }
        coveredAt = now
        return true
    }
}

/// A nonactivating panel takes the first click or keystroke without switching applications.
@MainActor
private final class BlackoutPanel: NSPanel {
    var onInput: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        backgroundColor = .black
        isOpaque = true
        hasShadow = false
        acceptsMouseMovedEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary,
                              .stationary, .ignoresCycle]
        setFrame(screen.frame, display: false)
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .scrollWheel, .gesture, .swipe, .magnify, .rotate, .tabletPoint:
            onInput?()
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if event.deltaX != 0 || event.deltaY != 0 { onInput?() }
        default:
            super.sendEvent(event)
        }
    }
}

@MainActor
final class ScreenBlackout {
    private var schedule = BlackoutSchedule()
    private var panels: [BlackoutPanel] = []
    private var inputCheck: Timer?
    private var cursorHidden = false

    // kCGAnyInputEventType. Read elapsed time only, never install a global event tap.
    static var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: .max)!)
    }

    func update(immediately: Bool = false) {
        guard schedule.shouldCover(now: ProcessInfo.processInfo.systemUptime,
                                   idle: Self.idleSeconds, immediately: immediately) else {
            if !panels.isEmpty { reset() }
            return
        }
        guard panels.isEmpty else { return }
        displayPanels()
        guard !panels.isEmpty else { reset(); return }
        cursorHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success
        // Only poll quickly while black. The app's existing two-second tick handles idle time.
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.panels.isEmpty else { return }
                self.update()
            }
        }
        inputCheck = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func displayPanels() {
        panels = NSScreen.screens.map { screen in
            let panel = BlackoutPanel(screen: screen)
            panel.onInput = { [weak self] in self?.reset() }
            panel.orderFrontRegardless()
            return panel
        }
        let focused = panels.first { $0.frame.contains(NSEvent.mouseLocation) } ?? panels.first
        focused?.makeKeyAndOrderFront(nil)
    }

    func screensChanged() {
        guard !panels.isEmpty else { return }
        let oldPanels = panels
        displayPanels()
        oldPanels.forEach { $0.orderOut(nil) }
        if panels.isEmpty { reset() }
    }

    func reset() {
        schedule = BlackoutSchedule()
        inputCheck?.invalidate()
        inputCheck = nil
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        if cursorHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            cursorHidden = false
        }
    }
}
