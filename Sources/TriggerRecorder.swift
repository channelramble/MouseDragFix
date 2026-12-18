import Cocoa
import Carbon.HIToolbox

/// Waits for the next mouse button or key press, to add it as a custom button in Settings › Buttons.
///
/// A mouse button that the mouse's own software or onboard memory has set to a keyboard key looks to
/// macOS exactly like that key being typed, so pressing the button here records the key.
final class TriggerRecorder: ObservableObject {
    enum Result { case standardButton(Int), custom(CustomTrigger) }

    @Published private(set) var isRecording = false
    private var monitors: [Any] = []
    private var observer: NSObjectProtocol?
    private var onRecord: ((Result) -> Void)?

    func start(_ onRecord: @escaping (Result) -> Void) {
        stop()
        self.onRecord = onRecord
        isRecording = true
        GestureEngine.isRecordingTrigger = true   // buttons and keys that already have actions must get through
        if let m = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .keyDown], handler: { [weak self] e in
            self?.handle(e) == true ? nil : e
        }) { monitors.append(m) }
        // The pointer may be resting over another app's window when the button is pressed.
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.otherMouseDown], handler: { [weak self] e in
            _ = self?.handle(e)
        }) { monitors.append(m) }
        // Gestures are off while recording, so never keep recording behind another app.
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                          object: nil, queue: .main) { [weak self] _ in self?.stop() }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        onRecord = nil
        GestureEngine.isRecordingTrigger = false
        if isRecording { isRecording = false }
    }

    deinit { stop() }

    /// Returns true when the event was used and should go no further.
    private func handle(_ e: NSEvent) -> Bool {
        guard isRecording else { return false }
        switch e.type {
        case .otherMouseDown:
            let b = e.buttonNumber
            finish(MouseButton.configurable.contains(b) ? .standardButton(b) : .custom(CustomTrigger(button: b)))
            return true
        case .keyDown:
            if e.keyCode == UInt16(kVK_Escape) { stop(); return true }
            if e.isARepeat { return true }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            var flags: UInt64 = 0
            if mods.contains(.command) { flags |= CGEventFlags.maskCommand.rawValue }
            if mods.contains(.option) { flags |= CGEventFlags.maskAlternate.rawValue }
            if mods.contains(.control) { flags |= CGEventFlags.maskControl.rawValue }
            if mods.contains(.shift) { flags |= CGEventFlags.maskShift.rawValue }
            let display = KeyNames.display(keyCode: e.keyCode, characters: e.charactersIgnoringModifiers, mods: mods)
            finish(.custom(CustomTrigger(keyCode: e.keyCode, modifiers: flags, display: display)))
            return true
        default:
            return false
        }
    }

    private func finish(_ result: Result) {
        let callback = onRecord
        stop()
        callback?(result)
    }
}
