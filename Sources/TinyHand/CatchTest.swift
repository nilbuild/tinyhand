import AppKit

/// Checks click catching without permission. Posting clicks needs permission, so this asks the window
/// server which window a click would hit, and hands made-up events straight to the overlay.
enum CatchTest {
    static func run() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        var ok = true
        func check(_ label: String, _ passed: Bool) {
            ok = ok && passed
            print(passed ? "ok  " : "FAIL", label)
        }
        func pump(_ seconds: Double) {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                if let e = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) {
                    app.sendEvent(e)
                }
            }
        }

        check("full access uses the tap", ClickAccess.catcher(controlsAllApps: true, hasScopedAccess: true) == .tap)
        check("chosen apps or no access uses the window", ClickAccess.catcher(controlsAllApps: false, hasScopedAccess: true) == .window)
        check("before 27.3 the tap needs permission", ClickAccess.catcher(controlsAllApps: false, hasScopedAccess: false) == nil)
        check("before 27.3 permission gives the tap", ClickAccess.catcher(controlsAllApps: true, hasScopedAccess: false) == .tap)
        print("     this process: trusted=\(AXIsProcessTrusted()) allApps=\(ClickAccess.controlsAllApps) catcher=\(ClickAccess.catcher.map { "\($0)" } ?? "none")")

        guard let screen = NSScreen.screens.first else {
            print("no screen")
            return false
        }
        let saved = CGEvent(source: nil)?.location ?? .zero
        let height = screen.frame.height
        func move(_ p: CGPoint) {
            CGWarpMouseCursorPosition(CGPoint(x: p.x, y: height - p.y))
            pump(0.4)
        }
        let middle = CGPoint(x: screen.frame.midX, y: screen.frame.midY)

        // macOS can bring a binary started from a terminal to the front; let that pass first.
        pump(1.5)
        let overlay = OverlayController()
        overlay.forcedCatcher = .window
        check("turns on", overlay.activate())
        func catches(_ p: CGPoint) -> Bool {
            NSWindow.windowNumber(at: p, belowWindowWithWindowNumber: 0) == overlay.windowNumber
        }
        // The window server takes a moment to notice that a window started or stopped taking clicks.
        func becomes(_ expected: Bool, at p: CGPoint) -> Bool {
            for _ in 0..<40 {
                if catches(p) == expected {
                    return true
                }
                // Someone may be moving the mouse while this runs.
                let now = NSEvent.mouseLocation
                if hypot(now.x - p.x, now.y - p.y) > 2 {
                    CGWarpMouseCursorPosition(CGPoint(x: p.x, y: height - p.y))
                }
                pump(0.05)
            }
            let m = NSEvent.mouseLocation
            print("     expected the pointer at \(Int(p.x)),\(Int(p.y)), it is at \(Int(m.x)),\(Int(m.y)), buttons \(NSEvent.pressedMouseButtons)")
            return false
        }
        move(middle)
        check("a click on the screen hits the overlay", becomes(true, at: middle))
        let bar = CGPoint(x: screen.frame.midX, y: screen.frame.maxY - 5)
        move(bar)
        check("a click on the menu bar gets through", becomes(false, at: bar))
        move(middle)
        check("the overlay is back after the menu bar", becomes(true, at: middle))
        if let c = overlay.toolbarButtonCenter(.laser) {
            move(c)
            check("a click on the toolbar gets through", becomes(false, at: c))
        }
        move(middle)

        func send(_ type: NSEvent.EventType) {
            if let e = NSEvent.mouseEvent(with: type, location: middle, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: overlay.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                app.sendEvent(e)
            }
        }
        send(.leftMouseDown)
        check("a press taps", overlay.debugState.hasPrefix("held=true"))
        CGWarpMouseCursorPosition(CGPoint(x: middle.x + 40, y: height - middle.y))
        send(.leftMouseDragged)
        check("a drag draws", overlay.debugState.contains("drawing=true"))
        send(.leftMouseUp)
        check("letting go ends the tap", overlay.debugState.hasPrefix("held=false downPoint=false drawing=false"))
        pump(0.3)
        let front = NSWorkspace.shared.frontmostApplication
        check("a tap doesn't take focus (front: \(front?.localizedName ?? "none"))", !app.isActive
            && front?.processIdentifier != getpid())

        overlay.suspendInput(true)
        check("steps aside for TinyHand's own menu", becomes(false, at: middle))
        overlay.suspendInput(false)
        check("catches again after the menu", becomes(true, at: middle))
        overlay.deactivate()
        check("turned off, clicks get through", becomes(false, at: middle))
        CGWarpMouseCursorPosition(saved)
        return ok
    }
}
