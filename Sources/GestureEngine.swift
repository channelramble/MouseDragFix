import Cocoa
import QuartzCore
import Carbon.HIToolbox

/// Owns the CGEvent taps and the per-button state machine:
/// click / double click / hold actions, click-and-drag effects, click-and-scroll effects,
/// plus routing of plain scroll-wheel events to the ScrollEngine.
///
/// A trigger is a mouse button, or a custom key: a keyboard key that a mouse button is set to send
/// (by the mouse's own software or onboard memory). Both run through the same state machine. A key
/// differs in two ways: its press and release arrive as key events, and the pointer movement while it
/// is held arrives as plain mouse-moved events, since no mouse button is down.
final class GestureEngine {
    /// Set while Settings is waiting for a button or key to add: everything passes through untouched,
    /// so buttons and keys that already have actions reach the Settings window too.
    static var isRecordingTrigger = false

    private(set) var isRunning = false
    private(set) var lastError: String?
    // Every event an active tap receives waits for this process, and macOS runs it at background
    // priority (ps -M shows 4) whenever Game Mode is on. So the active taps only take what they
    // consume or rewrite: the extra buttons always, the wheel only while it is rewritten.
    private var buttonTap: CFMachPort?
    private var wheelTap: CFMachPort?
    private var wheelTapEnabled = false
    private var tapUpdatePending = false
    // Custom keys: key presses only go through MouseDragFix while some custom key has actions, and
    // pointer movement only while one is held with a drag effect.
    private var keyTap: CFMachPort?
    private var keyTapEnabled = false
    private var moveTap: CFMachPort?
    private var moveTapEnabled = false
    // Left/right clicks and wheel turns only need watching (they stop drag-to-scroll momentum),
    // so they go to a listen-only tap that the system never waits for.
    private var listenTap: CFMachPort?
    private var taps: [(tap: CFMachPort, source: CFRunLoopSource)] = []   // everything makeTap created
    private var config: Config { SettingsStore.shared.config }

    let scrollEngine = ScrollEngine()
    private let zoomStream = ZoomStream()
    private let rotateStream = GestureStream(kind: .rotate)
    private var hold: Hold? {
        didSet { if hold !== oldValue { scheduleTapUpdate() } }   // click-and-scroll needs the wheel, a held key the pointer
    }
    private let dragScroll = DragScrollAnimator()
    private var lastClick: (id: String, time: CFTimeInterval, count: Int)?
    private var pendingClick: (timer: DispatchWorkItem, run: () -> Void)?
    private var appSwitcherOpen = false
    private var lastSpaceStep: CFTimeInterval = 0

    enum Axis { case undecided, horizontal, vertical }
    enum ScrollPhase: Int64 { case began = 1, changed = 2, ended = 4 }
    enum MomentumPhase: Int64 { case none = 0, begin = 1, `continue` = 2, end = 3 }

    final class Hold {
        let source: TriggerSource
        let cfg: ButtonConfig
        let start: CGPoint
        let clickCount: Int
        var accX = 0.0, accY = 0.0
        var dragStarted = false
        var axis: Axis = .undecided
        var holdFired = false
        var usedAsScrollModifier = false
        var holdTimer: Timer?
        var watchdog: Timer?          // custom keys: ends the hold if its key-up can no longer arrive
        var pointerFrozen = false
        // Fallback (hotkey-based Spaces switching when dock swipes are unavailable)
        var spaceAcc = 0.0, spaceFires = 0, lastSpaceFire: CFTimeInterval = 0, verticalFired = false
        init(source: TriggerSource, cfg: ButtonConfig, start: CGPoint, clickCount: Int) {
            self.source = source; self.cfg = cfg; self.start = start; self.clickCount = clickCount
        }

        /// True for the event that lets go of this hold's button or key.
        func isReleased(by type: CGEventType, _ event: CGEvent) -> Bool {
            switch source {
            case .button(let b): return type == .otherMouseUp && Int(event.getIntegerValueField(.mouseEventButtonNumber)) == b
            case .key(let code, _): return type == .keyUp && event.getIntegerValueField(.keyboardEventKeycode) == Int64(code)
            }
        }
    }


    // MARK: Lifecycle

    func start() {
        guard !isRunning else { return }
        let buttons: CGEventTapCallBack = { _, type, event, refcon in
            Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue().handle(type: type, event: event)
        }
        let wheel: CGEventTapCallBack = { _, type, event, refcon in
            let engine = Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                engine.wheelTapEnabled = false
                engine.updateTaps()   // back on only if the wheel is still being rewritten
                return Unmanaged.passUnretained(event)
            }
            return engine.handle(type: type, event: event)
        }
        let keys: CGEventTapCallBack = { _, type, event, refcon in
            let engine = Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                engine.keyTapEnabled = false
                if engine.hold?.source.isKey == true { engine.cancelHold() }   // its key-up may have been missed
                engine.updateTaps()
                return Unmanaged.passUnretained(event)
            }
            return engine.handle(type: type, event: event)
        }
        let moves: CGEventTapCallBack = { _, type, event, refcon in
            let engine = Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                engine.moveTapEnabled = false
                engine.updateTaps()   // back on only if a custom key is still held
                return Unmanaged.passUnretained(event)
            }
            return engine.handleMove(type: type, event: event)
        }
        let watch: CGEventTapCallBack = { _, type, event, refcon in
            Unmanaged<GestureEngine>.fromOpaque(refcon!).takeUnretainedValue().observe(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }
        guard let buttonTap = makeTap([.otherMouseDown, .otherMouseUp, .otherMouseDragged], .defaultTap, buttons),
              let wheelTap = makeTap([.scrollWheel], .defaultTap, wheel),
              let keyTap = makeTap([.keyDown, .keyUp], .defaultTap, keys),
              let moveTap = makeTap([.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged], .defaultTap, moves),
              let listenTap = makeTap([.leftMouseDown, .rightMouseDown, .scrollWheel], .listenOnly, watch) else {
            stop()
            lastError = "Could not create the event tap (Accessibility permission missing?)"
            Log.info(lastError!)
            return
        }
        self.buttonTap = buttonTap; self.wheelTap = wheelTap; self.listenTap = listenTap
        self.keyTap = keyTap; self.moveTap = moveTap
        CGEvent.tapEnable(tap: buttonTap, enable: true)
        CGEvent.tapEnable(tap: listenTap, enable: true)
        for tap in [wheelTap, keyTap, moveTap] { CGEvent.tapEnable(tap: tap, enable: false) }
        wheelTapEnabled = false; keyTapEnabled = false; moveTapEnabled = false
        updateTaps()
        isRunning = true
        lastError = nil
        Log.info("event tap running (dock swipes: \(DockSwipe.shared.available), SkyLight hotkeys: \(SkyLight.available))")
    }

    func stop() {
        cancelHold()
        dragScroll.cancel()
        for (tap, source) in taps {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)   // releasing it alone leaves a dead tap registered in WindowServer
        }
        taps = []; buttonTap = nil; wheelTap = nil; listenTap = nil; keyTap = nil; moveTap = nil
        wheelTapEnabled = false; keyTapEnabled = false; moveTapEnabled = false; isRunning = false
    }

    /// A HID-level tap ahead of other apps' taps (Mac Mouse Fix's included), serviced on the main run loop.
    private func makeTap(_ types: [CGEventType], _ options: CGEventTapOptions, _ callback: CGEventTapCallBack) -> CFMachPort? {
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: options,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { CFMachPortInvalidate(tap); return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        taps.append((tap, source))
        return tap
    }

    /// Switches the on-demand taps to match what is needed right now, so input only waits for MouseDragFix
    /// while it acts on it.
    ///
    /// Wheel: while it is rewritten, which is smooth scrolling (unless the app in front is on the Scrolling
    /// tab's list) or a held button with a click-and-scroll effect.
    /// Keys: while some custom key has actions set up.
    /// Pointer movement: while a custom key with a drag effect is held.
    func updateTaps() {
        let smooth = config.scroll.enabled && !scrollEngine.suspended
        set(wheelTap, &wheelTapEnabled, config.enabled && (smooth || (hold?.cfg.scroll ?? .off) != .off))
        set(keyTap, &keyTapEnabled, hold?.source.isKey == true || (config.enabled && config.hasCapturedKeyTriggers))
        set(moveTap, &moveTapEnabled, hold.map { $0.source.isKey && $0.cfg.drag != .off } ?? false)
    }

    private func set(_ tap: CFMachPort?, _ enabled: inout Bool, _ needed: Bool) {
        guard let tap, needed != enabled else { return }
        CGEvent.tapEnable(tap: tap, enable: needed)
        enabled = needed
    }

    /// Turns smooth scrolling off while an app from the Scrolling tab's list is in front.
    func setSmoothScrollingSuspended(_ on: Bool) {
        guard on != scrollEngine.suspended else { return }
        scrollEngine.suspended = on
        updateTaps()
    }

    /// Switching a tap on or off is a round trip to WindowServer (about 0.5 ms, up to 4 ms measured), so it
    /// runs once the current event has been answered rather than inside the tap callback.
    private func scheduleTapUpdate() {
        guard !tapUpdatePending else { return }
        tapUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            self?.tapUpdatePending = false
            self?.updateTaps()
        }
    }

    /// The listen-only tap: a left or right click, or a wheel turn, ends a drag-to-scroll's momentum.
    private func observe(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let listenTap { CGEvent.tapEnable(tap: listenTap, enable: true) }
            return
        }
        guard config.enabled, event.getIntegerValueField(.eventSourceUserData) != HotKeyPoster.eventTag else { return }
        dragScroll.cancel()
    }

    // MARK: Event tap

    /// Buttons, custom keys and the wheel. Internal rather than private so the state machine can be driven
    /// with constructed events in tests.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Log.info("tap disabled (\(type.rawValue)), re-enabling")
            if let buttonTap { CGEvent.tapEnable(tap: buttonTap, enable: true) }
            cancelHold() // a button-up may have been missed while the tap was off
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == HotKeyPoster.eventTag { return pass }
        // Always finish a hold we own, even if the app was disabled mid-press.
        if let h = hold, h.isReleased(by: type, event) {
            hold = nil
            h.holdTimer?.invalidate()
            release(h, at: h.source.isKey ? pointerLocation(event) : event.location, runActions: config.enabled)
            return nil
        }
        guard config.enabled else { return pass }
        if GestureEngine.isRecordingTrigger, type != .scrollWheel {
            cancelHold()
            return pass
        }

        switch type {
        case .scrollWheel:
            if let h = hold, h.cfg.scroll != .off, !h.dragStarted, event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 {
                h.usedAsScrollModifier = true
                h.holdTimer?.invalidate()
                modifiedScroll(h, event: event)
                return nil
            }
            return scrollEngine.handle(event, forced: nil) ? nil : pass   // the listen tap stops drag-to-scroll

        case .otherMouseDown:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            dragScroll.cancel()
            if let h = hold {
                if h.source == .button(button) { cancelHold() } else { return pass }   // missed button-up: clean up and start over
            }
            let cfg = config.button(button)
            guard cfg.isCaptured else { return pass }
            beginHold(.button(button), cfg, at: event.location)
            return nil

        case .otherMouseDragged:
            guard let h = hold, h.source == .button(Int(event.getIntegerValueField(.mouseEventButtonNumber))) else { return pass }
            let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
            drag(h, dx: dx, dy: dy)
            return nil

        case .keyDown:
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if let h = hold {
                guard case .key(let held, _) = h.source, held == code else { return pass }
                if isRepeat { return nil }   // the held key repeating
                cancelHold()                 // missed key-up: clean up and start over
            }
            guard let cfg = config.keyTrigger(code: code, flags: event.flags.rawValue) else { return pass }
            if isRepeat { return nil }       // still down after its hold was cancelled
            dragScroll.cancel()
            beginHold(.key(code: code, flags: event.flags.rawValue), cfg, at: pointerLocation(event))
            return nil

        default:
            return pass   // button and key releases that end a hold were handled above
        }
    }

    /// Pointer movement while a custom key is held. With a mouse button the movement arrives as that
    /// button's drag events; with a key no button is down, so it arrives as mouse-moved (or as another
    /// button's drag, which is used for the gesture but left for its app).
    func handleMove(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        guard let h = hold, h.source.isKey, h.cfg.drag != .off else { return pass }
        drag(h, dx: Double(event.getIntegerValueField(.mouseEventDeltaX)),
             dy: Double(event.getIntegerValueField(.mouseEventDeltaY)))
        return type == .mouseMoved ? nil : pass
    }

    /// Key events don't reliably carry the pointer position, so ask for the current one.
    private func pointerLocation(_ event: CGEvent) -> CGPoint { CGEvent(source: nil)?.location ?? event.location }

    private func beginHold(_ source: TriggerSource, _ cfg: ButtonConfig, at location: CGPoint) {
        let now = CACurrentMediaTime()
        var count = 1
        if let lc = lastClick, lc.id == source.id, now - lc.time < 0.35 { count = lc.count + 1 }
        lastClick = (source.id, now, count)
        let h = Hold(source: source, cfg: cfg, start: location, clickCount: count)
        hold = h
        if cfg.hold != .none {
            let t = Timer(timeInterval: 0.35, repeats: false) { [weak self, weak h] _ in
                guard let self, let h, self.hold === h, !h.dragStarted, !h.usedAsScrollModifier else { return }
                h.holdFired = true
                self.firePendingClick()
                ActionRunner.run(cfg.hold, shortcut: cfg.holdShortcut, source: source, at: h.start)
            }
            RunLoop.main.add(t, forMode: .common)
            h.holdTimer = t
        }
        if source.isKey {
            // While a password field has the keyboard (secure input), macOS stops sending key events to
            // taps, so this key's release would never arrive and the hold would swallow the pointer for good.
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self, weak h] _ in
                guard let self, let h, self.hold === h else { return }
                if IsSecureEventInputEnabled() { Log.info("secure input began while a custom key was held, ending its gesture"); self.cancelHold() }
            }
            RunLoop.main.add(t, forMode: .common)
            h.watchdog = t
        }
        Log.debug("hold start trigger=\(source.id) clickCount=\(count)")
    }

    // MARK: Click and drag

    private func drag(_ h: Hold, dx: Double, dy: Double) {
        h.accX += dx; h.accY += dy
        guard h.cfg.drag != .off, !h.holdFired else { return }   // a hold action already consumed this press
        let natural = config.spacesNaturalDirection ? 1.0 : -1.0

        if !h.dragStarted {
            let startThreshold = h.cfg.drag == .spacesAndMissionControl ? 8.0 : 3.0
            guard hypot(h.accX, h.accY) >= startThreshold else { return }
            h.dragStarted = true
            h.holdTimer?.invalidate()
            firePendingClick() // a click that preceded this drag was a real click
            if config.freezePointerDuringDrag {
                CGAssociateMouseAndMouseCursorPosition(0)
                CGWarpMouseCursorPosition(h.start)
                h.pointerFrozen = true
            }
            switch h.cfg.drag {
            case .spacesAndMissionControl:
                h.axis = abs(h.accX) >= abs(h.accY) ? .horizontal : .vertical
                if DockSwipe.shared.available {
                    DockSwipe.shared.begin(kind: h.axis == .horizontal ? .horizontal : .vertical,
                                           at: h.start, scaleMultiplier: config.spacesDragScale)
                    DockSwipe.shared.update(dx: h.accX * natural, dy: h.accY)
                } else {
                    h.spaceAcc = h.accX
                }
                Log.debug("spaces drag axis=\(h.axis) dockswipe=\(DockSwipe.shared.available)")
            case .scrollAndNavigate:
                dragScroll.begin()
                let (sx, sy) = dragScrollDeltas(h.accX, h.accY)
                dragScroll.input(dx: sx, dy: sy)
            case .off: break
            }
            return
        }

        switch h.cfg.drag {
        case .spacesAndMissionControl:
            if DockSwipe.shared.isActive {
                DockSwipe.shared.update(dx: dx * natural, dy: dy)
            } else {
                legacySpacesDrag(h, dx: dx * natural)
            }
        case .scrollAndNavigate:
            let (sx, sy) = dragScrollDeltas(dx, dy)
            dragScroll.input(dx: sx, dy: sy)
        case .off: break
        }
    }




    /// Hotkey-based Spaces switching, used only when real dock swipes are unavailable.
    private func legacySpacesDrag(_ h: Hold, dx: Double) {
        if h.axis == .horizontal {
            h.spaceAcc += dx
            let threshold = h.spaceFires == 0 ? 28.0 : 140.0
            if abs(h.spaceAcc) >= threshold {
                let now = CACurrentMediaTime()
                if now - h.lastSpaceFire > 0.3 {
                    HotKeyPoster.post(h.spaceAcc < 0 ? .moveRightASpace : .moveLeftASpace)
                    h.spaceFires += 1; h.lastSpaceFire = now
                }
                h.spaceAcc = 0
            }
        } else if !h.verticalFired, abs(h.accY) >= 28 {
            HotKeyPoster.post(h.accY < 0 ? .missionControl : .appExpose)
            h.verticalFired = true
        }
    }

    private func dragScrollDeltas(_ dx: Double, _ dy: Double) -> (Double, Double) {
        config.dragScrollInvert ? (-dx, -dy) : (dx, dy)
    }

    private func unfreeze(_ h: Hold) {
        if h.pointerFrozen { CGAssociateMouseAndMouseCursorPosition(1); h.pointerFrozen = false }
    }

    // MARK: Release → click actions

    /// Forcibly ends the current hold without running click actions (tap lost, app disabled, restart).
    func cancelHold() {
        guard let h = hold else { return }
        hold = nil
        h.holdTimer?.invalidate()
        release(h, at: nil, runActions: false)
    }

    private func release(_ h: Hold, at location: CGPoint?, runActions: Bool = true) {
        unfreeze(h)
        h.watchdog?.invalidate()
        Log.debug("release trigger=\(h.source.id) drag=\(h.dragStarted) hold=\(h.holdFired) scrollMod=\(h.usedAsScrollModifier)")

        if h.usedAsScrollModifier || h.dragStarted || h.holdFired { lastClick = nil } // not part of a double click
        if h.usedAsScrollModifier {
            zoomStream.finish(); rotateStream.finish()
            if appSwitcherOpen { HotKeyPoster.postKeyEvent(55, down: false, flags: 0); appSwitcherOpen = false }
            scrollEngine.flush()
            return
        }
        if h.dragStarted {
            switch h.cfg.drag {
            case .spacesAndMissionControl: DockSwipe.shared.end()
            case .scrollAndNavigate:
                // Let the smoothing animation drain; momentum starts from the speed it ends at.
                if runActions { dragScroll.end(momentum: config.dragScrollMomentum) } else { dragScroll.cancel() }
            case .off: break
            }
            return
        }
        if h.holdFired || !runActions { return }

        let cfg = h.cfg
        let loc = location ?? h.start
        if h.clickCount >= 2, cfg.doubleClick != .none {
            pendingClick?.timer.cancel(); pendingClick = nil
            lastClick = nil
            ActionRunner.run(cfg.doubleClick, shortcut: cfg.doubleClickShortcut, source: h.source, at: loc)
        } else if cfg.doubleClick != .none {
            // Wait briefly to see whether a second click follows.
            firePendingClick() // never leave an earlier button's click dangling
            let run = { ActionRunner.run(cfg.click, shortcut: cfg.clickShortcut, source: h.source, at: loc) }
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.pendingClick != nil else { return } // already fired or superseded
                self.pendingClick = nil
                run()
            }
            pendingClick = (timer, run)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: timer)
        } else {
            ActionRunner.run(cfg.click, shortcut: cfg.clickShortcut, source: h.source, at: loc)
        }
    }

    /// Runs a delayed single click right away (used when the following press became a drag or hold).
    private func firePendingClick() {
        guard let p = pendingClick else { return }
        pendingClick = nil
        p.timer.cancel()
        p.run()
    }

    // MARK: Click and scroll

    private func modifiedScroll(_ h: Hold, event: CGEvent) {
        var ticks = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        if ticks == 0 { ticks = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) }
        guard ticks != 0 else { return }
        let reverse = config.scroll.reverse ? -1.0 : 1.0
        switch h.cfg.scroll {
        case .zoom: zoomStream.add(ticks * reverse)                 // wheel up = zoom in
        case .rotate: rotateStream.add(ticks * 8 * reverse)
        case .switchSpaces:
            let now = CACurrentMediaTime()
            if now - lastSpaceStep > 0.25 {
                HotKeyPoster.post(ticks * reverse < 0 ? .moveRightASpace : .moveLeftASpace)  // wheel down = right
                lastSpaceStep = now
            }
        case .swiftScroll: _ = scrollEngine.handle(event, forced: .swift)
        case .preciseScroll: _ = scrollEngine.handle(event, forced: .precise)
        case .horizontalScroll: _ = scrollEngine.handle(event, forced: .horizontal)
        case .appSwitcher:
            let cmd = CGEventFlags.maskCommand.rawValue
            if !appSwitcherOpen {
                HotKeyPoster.postKeyEvent(55, down: true, flags: cmd)   // hold ⌘
                HotKeyPoster.postKeyEvent(48, down: true, flags: cmd); HotKeyPoster.postKeyEvent(48, down: false, flags: cmd)
                appSwitcherOpen = true
            } else {
                let flags = ticks * reverse > 0 ? cmd | CGEventFlags.maskShift.rawValue : cmd
                HotKeyPoster.postKeyEvent(48, down: true, flags: flags); HotKeyPoster.postKeyEvent(48, down: false, flags: flags)
            }
        case .off: break
        }
    }

}
