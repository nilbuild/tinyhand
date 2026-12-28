import AppKit
import Carbon.HIToolbox

final class OverlayController {
    // A non-activating panel, so a tap it catches doesn't take focus from the app underneath.
    private final class OverlayWindow: NSPanel {
        var onMouse: ((NSEvent) -> Void)?

        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }

        override func sendEvent(_ event: NSEvent) {
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown,
                 .leftMouseUp, .rightMouseUp, .otherMouseUp,
                 .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                 .scrollWheel:
                onMouse?(event)
            default:
                super.sendEvent(event)
            }
        }
    }

    private let window: OverlayWindow
    private let armView: ArmView
    private let inputTap = InputTap()
    private let tapSound = TapSound()
    private var interactHeld = false
    private var menuHover = false
    private var guardCursorUntil = Date.distantPast
    private var timer: Timer?
    private var currentFrame: CGRect?
    private var downPoint: CGPoint?
    private var buttonSeenDown = false
    private var dragEvents = 0

    private let toolbar = Toolbar()
    private var revealUntil = Date.distantPast
    private var normalCursor = false
    private var ownMenuOpen = false
    private var menuRects: [CGRect] = []
    private var lastMenuScan = Date.distantPast
    private var menuOpeningUntil = Date.distantPast
    private var escHotKey: UInt32?
    private var styleHotKeys: [UInt32?] = []
    private var lastPermissionCheck = Date.distantPast

    private static let busyInterval: TimeInterval = 1.0 / 120.0
    private static let idleInterval: TimeInterval = 1.0 / 20.0
    private static let idleAfter: TimeInterval = 0.5
    private static let menuScanFast: TimeInterval = 0.05
    private static let menuScanSlow: TimeInterval = 0.25
    private var timerInterval: TimeInterval = 0
    private var idleMonitors: [Any] = []
    private var lastMouse: CGPoint?
    private var stillSince = Date()
    private var lastButtonEvent = Date.distantPast

    private(set) var isActive = false
    private var activity: NSObjectProtocol?
    private var catcher: ClickCatcher?
    private var passedClickMonitor: Any?
    private var wheelYieldUntil = Date.distantPast
    private var shiftPoll: Timer?
    private var polledFlags: NSEvent.ModifierFlags = []
    private var shiftMonitors: [Any] = []
    private var shiftDownAt: Date?
    private var shiftDownInputs: UInt32 = 0
    private var lastShiftTap = Date.distantPast
    private var lastShiftTapInputs: UInt32 = 0

    private static let scrollYield: TimeInterval = 0.15
    private static let shiftTapMax: TimeInterval = 0.3
    private static let shiftDoubleMax: TimeInterval = 0.35
    var onActiveChanged: (() -> Void)?
    var onNeedsPermission: (() -> Void)?

    init() {
        let frame = (NSScreen.main ?? NSScreen.screens.first).map { $0.frame }
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        window = OverlayWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

        armView = ArmView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = armView

        window.onMouse = { [weak self] event in
            self?.windowCaught(event)
        }
        inputTap.onMouseDown = { [weak self] in
            guard let self = self else {
                return
            }
            self.armView.press()
            self.armView.held = true
            self.tapSound.play()
            self.toolbar.hideHint()
            self.downPoint = self.localMouse()
            self.dragEvents = 0
            Log.write("press at \(self.downPoint.map { "\(Int($0.x)),\(Int($0.y))" } ?? "?")")
            self.noteButtonEvent()
        }
        inputTap.onLeftDragged = { [weak self] in
            self?.dragEvents += 1
            self?.drag()
            self?.wake()
        }
        inputTap.onMouseUp = { [weak self] in
            self?.release()
            self?.noteButtonEvent()
        }
        inputTap.onInteractDown = { [weak self] in
            self?.armView.press()
            self?.armView.held = true
            self?.noteButtonEvent()
        }
        inputTap.onInteractUp = { [weak self] in
            self?.armView.held = false
            self?.guardCursorUntil = Date().addingTimeInterval(2)
            CursorHider.reassert(urgent: true)
            self?.noteButtonEvent()
        }
        inputTap.onPassThroughPress = { [weak self] location in
            guard let screen = self?.currentScreen() else {
                return
            }
            let bar = OverlayController.cgRect(OverlayController.menuBarRect(screen))
            if bar.contains(location) {
                self?.menuOpeningUntil = Date().addingTimeInterval(1)
            }
            self?.noteButtonEvent()
        }
        inputTap.onScreenLocked = { [weak self] in
            self?.turnOffForSystem("click on locked screen")
        }
        observeLockAndSleep()

        toolbar.onPick = { [weak self] style in
            self?.pick(style)
        }
        toolbar.onToggleSound = { [weak self] in
            self?.soundOn.toggle()
        }
        toolbar.onExit = { [weak self] in
            self?.exit()
        }
        toolbar.onFixPermission = { [weak self] in
            self?.exit()
            self?.onNeedsPermission?()
        }
        toolbar.select(armView.style)
        tapSound.enabled = soundOn
        toolbar.setSoundOn(soundOn)
        NotificationCenter.default.addObserver(forName: Preferences.changed, object: nil, queue: .main) { [weak self] _ in
            self?.syncSound()
            self?.inputTap.interactKey = Preferences.interactKey.cgFlags
            if let self = self, !Preferences.doubleShiftClickThrough, self.isClickThrough {
                self.setClickThrough(false)
            }
            self?.syncStyleHotKeys()
            self?.armView.updateInkColor()
            self?.tapSound.load(Preferences.tapSound)
            if let self = self, self.armView.style != PointerStyle.saved {
                self.pick(PointerStyle.saved)
            }
        }
    }

    var soundOn: Bool {
        get { armView.style == .laser ? Preferences.laserSound : Preferences.handSound }
        set {
            if armView.style == .laser {
                Preferences.laserSound = newValue
            } else {
                Preferences.handSound = newValue
            }
        }
    }
    var onSoundChanged: (() -> Void)?

    func pick(_ style: PointerStyle) {
        armView.setStyle(style)
        PointerStyle.saved = armView.style
        toolbar.select(armView.style)
        syncSound()
    }

    private func syncSound() {
        tapSound.enabled = soundOn
        toolbar.setSoundOn(soundOn)
        onSoundChanged?()
    }

    var extraPassThrough: (() -> [CGRect])?

    func suspendInput(_ suspended: Bool) {
        guard isActive, let catcher = catcher else {
            return
        }
        ownMenuOpen = suspended
        if catcher == .tap {
            inputTap.setActive(!suspended)
        }
        if let screen = currentScreen() {
            updateZones(mouse: NSEvent.mouseLocation, screen: screen)
        }
        if catcher == .window {
            updateWindowCatching()
        }
    }

    func exit() {
        clearInk()
        deactivate()
    }

    private func observeLockAndSleep() {
        let distributed = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screensaver.didstart"] {
            distributed.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                self?.turnOffForSystem(name)
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in names {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.turnOffForSystem(name.rawValue)
            }
        }
        workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.followSpace()
        }
    }

    private func followSpace() {
        guard isActive else {
            return
        }
        let onSpace = window.isOnActiveSpace
        Log.write("space changed, overlay on active space=\(onSpace)")
        if onSpace {
            return
        }
        window.orderFrontRegardless()
        toolbar.show()
        currentFrame = nil
        tick()
        Log.write("re-showed overlay, now on active space=\(window.isOnActiveSpace)")
    }

    var isClickThrough: Bool {
        isActive && inputTap.clickThrough
    }

    // The overlay covers everything, so it steps aside wherever a click is meant to get through.
    private func updateWindowCatching() {
        // Never switch halfway through a press, or a drag would change hands.
        guard NSEvent.pressedMouseButtons == 0 else {
            return
        }
        let mouse = OverlayController.cgPoint(NSEvent.mouseLocation)
        let yields = interactHeld || inputTap.clickThrough || ownMenuOpen || Date() < wheelYieldUntil
            || inputTap.passThroughRects.contains { $0.contains(mouse) }
        if window.ignoresMouseEvents != yields {
            window.ignoresMouseEvents = yields
        }
    }

    private func windowCaughtScroll(_ event: NSEvent) {
        // Passing a scroll on would need permission, so the overlay gets out of its way instead.
        // A trackpad gesture stays with the window it started on, so only a wheel gets anything from stepping aside.
        guard event.phase.isEmpty, event.momentumPhase.isEmpty else {
            return
        }
        wheelYieldUntil = Date().addingTimeInterval(OverlayController.scrollYield)
        wake()
        updateWindowCatching()
    }

    private func windowCaught(_ event: NSEvent) {
        guard isActive, catcher == .window else {
            return
        }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            inputTap.onMouseDown?()
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            inputTap.onMouseUp?()
        case .leftMouseDragged:
            inputTap.onLeftDragged?()
        case .scrollWheel:
            windowCaughtScroll(event)
        default:
            break
        }
    }

    // Sees only clicks that went to other apps: the ones the overlay stepped aside for.
    private func installPassedClickMonitor() {
        guard passedClickMonitor == nil else {
            return
        }
        let events: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
        ]
        passedClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            guard let self = self else {
                return
            }
            switch event.type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if self.interactHeld || self.inputTap.clickThrough {
                    self.inputTap.onInteractDown?()
                } else {
                    self.inputTap.onPassThroughPress?(OverlayController.cgPoint(NSEvent.mouseLocation))
                }
            default:
                if self.armView.held {
                    self.inputTap.onInteractUp?()
                }
            }
        }
    }

    private func installShiftMonitors() {
        guard shiftMonitors.isEmpty, shiftPoll == nil else {
            return
        }
        if catcher == .window {
            // Watching the keyboard in other apps needs permission; reading the modifier state doesn't.
            polledFlags = []
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                self?.pollShift()
            }
            RunLoop.main.add(t, forMode: .common)
            shiftPoll = t
            return
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.shiftChanged(event.modifierFlags)
        }) {
            shiftMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.shiftChanged(event.modifierFlags)
            return event
        }) {
            shiftMonitors.append(local)
        }
    }

    private func pollShift() {
        let raw = CGEventSource.flagsState(.hidSystemState).rawValue
        let flags = NSEvent.ModifierFlags(rawValue: UInt(raw)).intersection([.shift, .control, .option, .command])
        guard flags != polledFlags else {
            return
        }
        polledFlags = flags
        wake()
        shiftChanged(flags)
    }

    private func removeShiftMonitors() {
        shiftPoll?.invalidate()
        shiftPoll = nil
        shiftMonitors.forEach(NSEvent.removeMonitor)
        shiftMonitors = []
        shiftDownAt = nil
        lastShiftTap = .distantPast
    }

    // Keys and clicks pressed since boot. Comparing it across a Shift tap tells a clean tap
    // from typing a capital letter, without reading which keys were pressed.
    private static func inputCount() -> UInt32 {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        return types.reduce(0) { $0 &+ CGEventSource.counterForEventType(.hidSystemState, eventType: $1) }
    }

    private func shiftChanged(_ flags: NSEvent.ModifierFlags) {
        if armView.ink.isDrawing {
            applyDrawingKeys()
        }
        guard Preferences.doubleShiftClickThrough else {
            return
        }
        let held = flags.intersection([.shift, .control, .option, .command])
        if held == .shift {
            shiftDownAt = Date()
            shiftDownInputs = OverlayController.inputCount()
            return
        }
        guard held.isEmpty, let down = shiftDownAt else {
            shiftDownAt = nil
            lastShiftTap = .distantPast
            return
        }
        shiftDownAt = nil
        let inputs = OverlayController.inputCount()
        let now = Date()
        guard now.timeIntervalSince(down) < OverlayController.shiftTapMax, inputs == shiftDownInputs else {
            lastShiftTap = .distantPast
            return
        }
        let isDouble = down.timeIntervalSince(lastShiftTap) < OverlayController.shiftDoubleMax
            && shiftDownInputs == lastShiftTapInputs
        if isDouble {
            lastShiftTap = .distantPast
            setClickThrough(!inputTap.clickThrough)
            return
        }
        lastShiftTap = now
        lastShiftTapInputs = inputs
    }

    private func setClickThrough(_ on: Bool) {
        guard isActive else {
            return
        }
        inputTap.clickThrough = on
        Log.write(on ? "click-through on" : "click-through off")
        if on {
            release()
        }
        toolbar.showHint(on
            ? [("Clicks go through", "the hand stays"), ("Double-tap ⇧", "to tap again")]
            : [("Taps", "clicks don't reach apps"), ("Double-tap ⇧", "to click through")])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.toolbar.hideHint()
        }
        wake()
        onActiveChanged?()
    }

    private func turnOffForSystem(_ reason: String) {
        guard isActive else {
            return
        }
        Log.write("turning pointer off: \(reason)")
        deactivate()
    }

    private func release() {
        if let start = downPoint {
            let moved = localMouse().map { Int(hypot($0.x - start.x, $0.y - start.y)) } ?? -1
            Log.write("release, drag events=\(dragEvents) moved=\(moved)pt stroke drawn=\(armView.ink.isDrawing)")
        }
        buttonSeenDown = false
        armView.held = false
        downPoint = nil
        armView.ink.end()
    }

    var style: PointerStyle { armView.style }

    var tapMaxWaitMs: Double { inputTap.maxWaitMs }

    func resetTapWait() {
        inputTap.resetWait()
    }

    func toolbarButtonCenter(_ style: PointerStyle) -> CGPoint? {
        toolbar.center(of: style)
    }

    var windowNumber: Int { window.windowNumber }

    var inkStrokes: Int { armView.ink.layer.sublayers?.count ?? 0 }

    var debugState: String {
        "held=\(armView.held) downPoint=\(downPoint != nil) drawing=\(armView.ink.isDrawing) strokes=\(inkStrokes)"
    }

    func clearInk() {
        armView.ink.clear()
    }

    private func drag() {
        guard let start = downPoint, let p = localMouse() else {
            return
        }
        let ink = armView.ink
        if !ink.isDrawing {
            if hypot(p.x - start.x, p.y - start.y) < 4 {
                return
            }
            ink.begin(at: start, width: armView.inkWidth)
        }
        applyDrawingKeys()
        ink.extend(to: p)
    }

    private func applyDrawingKeys() {
        let flags = CGEventSource.flagsState(.hidSystemState)
        armView.ink.arrow = flags.contains(.maskCommand)
        armView.ink.shape = InkShape(flags)
    }

    private func localMouse() -> CGPoint? {
        guard let frame = currentFrame else {
            return nil
        }
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x - frame.origin.x, y: mouse.y - frame.origin.y)
    }

    func toggle() {
        if isActive {
            deactivate()
            return
        }
        activate()
    }

    /// Lets a test pick the catcher whatever the permission is.
    var forcedCatcher: ClickCatcher?

    static let hintShownKey = "firstRunHintShown"

    @discardableResult
    func activate() -> Bool {
        guard !isActive else {
            return catcher != nil
        }
        catcher = forcedCatcher ?? ClickAccess.catcher
        guard catcher != nil else {
            Log.write("activate skipped: not trusted")
            onNeedsPermission?()
            return false
        }
        isActive = true
        currentFrame = nil
        tapSound.warm()

        CursorHider.hide()
        tick()
        window.orderFrontRegardless()

        stillSince = Date()
        runTimer(every: OverlayController.busyInterval)

        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "TinyHand pointer is on")
        if catcher == .tap && !inputTap.install() {
            catcher = nil
        }
        let installed = catcher != nil
        inputTap.interactKey = Preferences.interactKey.cgFlags
        inputTap.clickThrough = false
        installShiftMonitors()
        inputTap.setActive(catcher == .tap)
        if catcher == .window {
            installPassedClickMonitor()
            updateWindowCatching()
        }
        Log.write("activate trusted=\(AXIsProcessTrusted()) allApps=\(ClickAccess.controlsAllApps) catcher=\(catcher.map { "\($0)" } ?? "none")")

        if let screen = currentScreen() {
            toolbar.place(on: screen)
        }
        toolbar.setNeedsPermission(!installed)
        toolbar.show()
        revealUntil = Date().addingTimeInterval(3)
        if installed && !UserDefaults.standard.bool(forKey: OverlayController.hintShownKey) {
            UserDefaults.standard.set(true, forKey: OverlayController.hintShownKey)
            var parts: [(key: String, text: String)] = [("Click", "to tap"), ("Drag", "to draw")]
            if Preferences.interactKey != .off {
                parts.append(("Hold \(Preferences.interactKey.symbol)", "to click for real"))
            }
            if Preferences.doubleShiftClickThrough {
                parts.append(("Double-tap ⇧", "to click through"))
            }
            parts.append(("Esc", "to exit"))
            toolbar.showHint(parts)
            revealUntil = Date().addingTimeInterval(10)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.toolbar.hideHint()
            }
        }
        setEscEnabled(true)
        syncStyleHotKeys()
        onActiveChanged?()
        return installed
    }

    func deactivate() {
        guard isActive else {
            return
        }
        isActive = false

        timer?.invalidate()
        timer = nil
        timerInterval = 0
        removeIdleMonitors()
        removeShiftMonitors()
        if let monitor = passedClickMonitor {
            NSEvent.removeMonitor(monitor)
            passedClickMonitor = nil
        }
        inputTap.setActive(false)
        inputTap.clickThrough = false
        if let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
        armView.held = false
        downPoint = nil
        armView.ink.clear()
        window.ignoresMouseEvents = true
        window.orderOut(nil)
        toolbar.hide()
        normalCursor = false
        armView.pointerHidden = false
        inputTap.passThroughRects = []
        setEscEnabled(false)
        syncStyleHotKeys()
        ownMenuOpen = false
        CursorHider.show()
        onActiveChanged?()
    }

    private func updateZones(mouse: CGPoint, screen: NSScreen) {
        let f = toolbar.frame
        let near = f.insetBy(dx: -80, dy: 0).union(f.offsetBy(dx: 0, dy: 90)).insetBy(dx: 0, dy: -10).contains(mouse)
        let needsPermission = catcher == nil
        let drawing = armView.ink.isDrawing
        toolbar.setRevealed(needsPermission || (Preferences.showToolbar && !drawing && (near || Date() < revealUntil)))

        let menuLikely = !menuRects.isEmpty || ownMenuOpen || Date() < menuOpeningUntil
            || Date().timeIntervalSince(lastButtonEvent) < 2
            || OverlayController.menuBarRect(screen).insetBy(dx: 0, dy: -40).contains(mouse)
        let scanEvery = menuLikely ? OverlayController.menuScanFast : OverlayController.menuScanSlow
        if Date().timeIntervalSince(lastMenuScan) > scanEvery {
            lastMenuScan = Date()
            menuRects = OverlayController.openMenus()
        }
        let menuBar = OverlayController.menuBarRect(screen)
        let cgMouse = OverlayController.cgPoint(mouse)
        let overMenu = menuBar.contains(mouse) || menuRects.contains { $0.contains(cgMouse) }
            || Date() < menuOpeningUntil
        let key = Preferences.interactKey.cgFlags
        let interacting = (!key.isEmpty && CGEventSource.flagsState(.hidSystemState).contains(key)) || inputTap.interactPressing
        interactHeld = interacting
        menuHover = overMenu
        let through = inputTap.clickThrough
        let normal = !drawing && !Preferences.interactKeepsHand && ((interacting && !through) || overMenu || ownMenuOpen)
        setEscEnabled(menuRects.isEmpty && !ownMenuOpen && !through)

        if normal != normalCursor {
            let at = "at \(Int(mouse.x)),\(Int(mouse.y))"
            let why = interacting ? "interact key" : menuBar.contains(mouse) ? "menu bar" : "menu"
            Log.write(normal ? "real cursor (\(why)) \(at)" : "pointer back \(at)")
            normalCursor = normal
            armView.pointerHidden = normal
            if normal {
                CursorHider.show()
            } else {
                CursorHider.hide()
            }
        }

        var rects = (extraPassThrough?() ?? []).map(OverlayController.cgRect)
        rects.append(OverlayController.cgRect(menuBar))
        rects.append(contentsOf: menuRects)
        if toolbar.revealed {
            rects.append(OverlayController.cgRect(f))
        }
        inputTap.passThroughRects = rects
    }

    private func setEscEnabled(_ enabled: Bool) {
        if enabled && isActive && escHotKey == nil {
            escHotKey = HotKeyCenter.shared.register(keyCode: UInt32(kVK_Escape), modifiers: 0) { [weak self] in
                self?.exit()
            }
        }
        if !enabled, let id = escHotKey {
            HotKeyCenter.shared.unregister(id)
            escHotKey = nil
        }
    }

    private func syncStyleHotKeys() {
        let wanted = isActive && Preferences.pointerShortcuts ? Preferences.pinnedStyles.count : 0
        guard styleHotKeys.count != wanted else {
            return
        }
        styleHotKeys.compactMap { $0 }.forEach(HotKeyCenter.shared.unregister)
        styleHotKeys = Shortcut.pointerKeyCodes.prefix(wanted).enumerated().map { index, keyCode in
            let id = HotKeyCenter.shared.register(keyCode: keyCode, modifiers: Shortcut.pointerModifiers) { [weak self] in
                self?.pickPinned(index)
            }
            if id == nil {
                Log.write("shortcut \(Shortcut.pointerDisplay(index)) is taken")
            }
            return id
        }
    }

    private func pickPinned(_ index: Int) {
        let pinned = Preferences.pinnedStyles
        guard pinned.indices.contains(index) else {
            return
        }
        pick(pinned[index])
    }

    private static func menuBarRect(_ screen: NSScreen) -> CGRect {
        let height = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
        return CGRect(x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width, height: height)
    }

    private static func openMenus() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            return []
        }
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == menuLevel,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else {
                return nil
            }
            return rect
        }
    }

    private static func cgPoint(_ p: CGPoint) -> CGPoint {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: p.x, y: primaryH - p.y)
    }

    private func checkPermission() {
        guard catcher == nil, Date().timeIntervalSince(lastPermissionCheck) > 1 else {
            return
        }
        lastPermissionCheck = Date()
        guard ClickAccess.catcher == .tap, inputTap.install() else {
            return
        }
        catcher = .tap
        Log.write("permission granted while running; tap installed")
        inputTap.setActive(true)
        toolbar.setNeedsPermission(false)
    }

    private static func cgRect(_ r: CGRect) -> CGRect {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }

    func runClickTest() {
        func time(_ label: String, _ body: () -> Void) {
            let t = CFAbsoluteTimeGetCurrent()
            body()
            print(String(format: "%@: %.1f ms", label, (CFAbsoluteTimeGetCurrent() - t) * 1000))
        }
        func spin(_ seconds: Double) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        tick()
        time("tick") { tick() }
        time("mouseDown (tap callback)") { inputTap.simulate(.leftMouseDown) }
        time("mouseDown (deferred work)") { spin(0.01) }
        time("10 ticks while held") { for _ in 0..<10 { tick() } }
        time("mouseUp (tap callback)") { inputTap.simulate(.leftMouseUp) }
        spin(0.01)
        spin(0.3)
        time("second click (tap callbacks)") {
            inputTap.simulate(.leftMouseDown)
            inputTap.simulate(.leftMouseUp)
        }
        spin(0.05)
        time("drag x50 (tap callbacks)") {
            inputTap.simulate(.leftMouseDown)
            for _ in 0..<50 { inputTap.simulate(.leftMouseDragged) }
            inputTap.simulate(.leftMouseUp)
        }
        spin(0.05)
        time("ticks after up") { for _ in 0..<20 { tick() } }
        print("held after up:", armView.held, "drawing:", armView.ink.isDrawing)
    }

    private func currentScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func runTimer(every interval: TimeInterval) {
        if timer != nil && interval == timerInterval {
            return
        }
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        timerInterval = interval
    }

    private func noteButtonEvent() {
        lastButtonEvent = Date()
        wake()
    }

    private func wake() {
        stillSince = Date()
        guard isActive, timerInterval != OverlayController.busyInterval else {
            return
        }
        removeIdleMonitors()
        runTimer(every: OverlayController.busyInterval)
        tick()
    }

    private func updatePace(busy: Bool) {
        if timerInterval == OverlayController.idleInterval {
            if busy {
                wake()
            }
            return
        }
        let still = Date().timeIntervalSince(stillSince) > OverlayController.idleAfter
        guard still, !busy, !armView.held, !armView.isSettling, !armView.ink.isDrawing else {
            return
        }
        installIdleMonitors()
        runTimer(every: OverlayController.idleInterval)
    }

    private func installIdleMonitors() {
        guard idleMonitors.isEmpty else {
            return
        }
        let events: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .flagsChanged,
        ]
        // Without permission the modifier keys are polled instead, see pollShift.
        let elsewhere = catcher == .window ? events.subtracting(.flagsChanged) : events
        if let global = NSEvent.addGlobalMonitorForEvents(matching: elsewhere, handler: { [weak self] _ in
            self?.wake()
        }) {
            idleMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.wake()
            return event
        }) {
            idleMonitors.append(local)
        }
    }

    private func removeIdleMonitors() {
        idleMonitors.forEach(NSEvent.removeMonitor)
        idleMonitors = []
    }

    private func tick() {
        let mouse = NSEvent.mouseLocation
        guard let screen = currentScreen() else {
            return
        }

        if currentFrame != screen.frame {
            let moving = currentFrame != nil
            currentFrame = screen.frame
            if moving {
                release()
                revealUntil = Date().addingTimeInterval(1.5)
            }
            armView.ink.clear()
            window.setFrame(screen.frame, display: false)
            armView.frame = NSRect(origin: .zero, size: screen.frame.size)
            toolbar.place(on: screen)
        }

        if mouse != lastMouse {
            lastMouse = mouse
            stillSince = Date()
            if catcher == .window {
                wake()
            }
        }

        updateZones(mouse: mouse, screen: screen)
        // Finding the Dock needs permission, and the overlay already covers it when it catches clicks.
        let overDock = catcher != .window && DockArea.contains(OverlayController.cgPoint(mouse))
        if catcher == .window {
            updateWindowCatching()
        } else {
            let catchMouse = overDock && inputTap.isInstalled && !normalCursor && !interactHeld && !inputTap.clickThrough
            if window.ignoresMouseEvents == catchMouse {
                window.ignoresMouseEvents = !catchMouse
            }
        }
        let urgent = interactHeld || menuHover || Date() < guardCursorUntil
        if !normalCursor {
            CursorHider.reassert(fighting: overDock, urgent: urgent)
        }
        checkPermission()

        let local = CGPoint(x: mouse.x - screen.frame.origin.x, y: mouse.y - screen.frame.origin.y)
        armView.aim(cursor: local)
        guard downPoint != nil else {
            let busy = overDock || Date() < wheelYieldUntil || (!normalCursor && urgent) || CursorHider.isSettling
            updatePace(busy: busy)
            return
        }
        let down = CGEventSource.buttonState(.hidSystemState, button: .left)
        if down {
            buttonSeenDown = true
        }
        if buttonSeenDown && !down {
            release()
            return
        }
        drag()
    }
}
