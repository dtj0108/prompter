import AppKit

enum HotkeyKey: String, CaseIterable, Identifiable {
    case rightOption
    case rightCommand
    case rightShift
    case fn

    var id: String { rawValue }

    var keyCode: UInt16 {
        switch self {
        case .rightOption: return 61
        case .rightCommand: return 54
        case .rightShift: return 60
        case .fn: return 63
        }
    }

    var flag: NSEvent.ModifierFlags {
        switch self {
        case .rightOption: return .option
        case .rightCommand: return .command
        case .rightShift: return .shift
        case .fn: return .function
        }
    }

    var display: String {
        switch self {
        case .rightOption: return "Right ⌥ Option"
        case .rightCommand: return "Right ⌘ Command"
        case .rightShift: return "Right ⇧ Shift"
        case .fn: return "fn (Globe)"
        }
    }

    var shortDisplay: String {
        switch self {
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .rightShift: return "Right ⇧"
        case .fn: return "fn"
        }
    }
}

/// Hold-to-talk (hold, talk, release) and hands-free (tap, talk, tap again) for
/// the built-in choices, user-recorded keyboard shortcuts, and auxiliary mouse
/// buttons. Event monitors remain passive so normal keyboard and mouse behavior
/// continues alongside Prompter.
final class HotkeyMonitor {
    /// (mode, handsFree)
    var onBegin: ((DictationMode, Bool) -> Void)?
    var onCommit: (() -> Void)?
    var onAbort: (() -> Void)?

    private enum State {
        case idle
        case pending(mode: DictationMode, shortcut: HotkeyShortcut)
        case active(mode: DictationMode, shortcut: HotkeyShortcut)
        /// Hands-free: recording continues after the tap; any shortcut for this mode commits.
        case latched(mode: DictationMode, shortcut: HotkeyShortcut)
        /// A finishing press must be released before another shortcut can begin.
        case releasing(shortcut: HotkeyShortcut)
    }

    private var state: State = .idle
    /// Off while the headless self-test drives synthetic events, so it never
    /// writes fake trigger lines into the user's prompter.log.
    nonisolated(unsafe) private static var loggingEnabled = true
    private static func log(_ message: String) {
        if loggingEnabled { Log.write(message) }
    }
    private var holdTimer: DispatchWorkItem?
    private var monitors: [Any] = []

    private let configProvider: () -> Config

    init(configProvider: @escaping () -> Config = { ConfigStore.shared.config }) {
        self.configProvider = configProvider
    }

    func start() {
        stop()
        let flagsHandler: (NSEvent) -> Void = { [weak self] event in
            self?.handleFlagsChanged(event)
        }
        let keyHandler: (NSEvent) -> Void = { [weak self] event in
            self?.handleKeyDown(event)
        }
        let keyUpHandler: (NSEvent) -> Void = { [weak self] event in
            self?.handleKeyUp(event)
        }
        let mouseDownHandler: (NSEvent) -> Void = { [weak self] event in
            self?.handleMouseDown(event)
        }
        let mouseUpHandler: (NSEvent) -> Void = { [weak self] event in
            self?.handleMouseUp(event)
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flagsHandler) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keyHandler) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyUp, handler: keyUpHandler) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .otherMouseDown, handler: mouseDownHandler) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .otherMouseUp, handler: mouseUpHandler) { monitors.append(m) }
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            flagsHandler(event)
            return event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            keyHandler(event)
            return event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in
            keyUpHandler(event)
            return event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { event in
            mouseDownHandler(event)
            return event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { event in
            mouseUpHandler(event)
            return event
        } as Any)
    }

    func stop() {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        holdTimer?.cancel()
        state = .idle
    }

    /// Drop an in-progress key gesture without unregistering the event monitors.
    /// Used while a shortcut-recorder UI has keyboard focus.
    func resetState() {
        holdTimer?.cancel()
        state = .idle
    }

    private var candidates: [(HotkeyShortcut, DictationMode)] {
        let config = configProvider()
        let dictation = config.shortcuts(for: .dictate)
        // Preserve Dictation priority for any conflicting legacy config.
        let prompt = config.shortcuts(for: .prompt).filter { !dictation.contains($0) }
        return dictation.map { ($0, .dictate) } + prompt.map { ($0, .prompt) }
    }

    private func stoppingShortcuts(for mode: DictationMode, startedWith shortcut: HotkeyShortcut) -> [HotkeyShortcut] {
        [shortcut] + candidates.filter { $0.1 == mode }.map { $0.0 }
    }

    func handleFlagsChanged(_ event: NSEvent) {
        let code = event.keyCode
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch state {
        case .idle:
            for (shortcut, mode) in candidates where shortcut.isModifierOnly && code == shortcut.keyCode {
                // Key must be going DOWN (its flag now present) and be the only modifier
                // held. Caps Lock doesn't count — it sits in the flags of every event
                // while engaged and would otherwise silently disable the hotkeys.
                guard shortcut.modifierIsDown(in: event),
                      flags.intersection(HotkeyShortcut.relevantModifiers) == shortcut.modifiers else { return }
                beginPending(mode: mode, shortcut: shortcut)
                return
            }

        case .pending(let mode, let shortcut):
            if shortcut.isMouseButton { return }
            if !shortcut.isModifierOnly {
                if !shortcut.requiredModifiersAreDown(in: event) {
                    completeTap(mode: mode, shortcut: shortcut)
                }
                return
            }

            // The same key can't be pressed twice, so a same-key event before the hold
            // threshold is its release — a TAP. A different key means a shortcut chord.
            holdTimer?.cancel()
            if code == shortcut.keyCode, !shortcut.modifierIsDown(in: event) {
                completeTap(mode: mode, shortcut: shortcut)
            } else {
                state = .idle
            }

        case .active(_, let shortcut):
            if shortcut.isMouseButton { return }
            // A second event for the held key is necessarily its release. Judging by
            // keyCode (not aggregate flags) keeps this correct when the same-named
            // modifier on the other side of the keyboard is also down.
            let released = shortcut.isModifierOnly
                ? code == shortcut.keyCode && !shortcut.modifierIsDown(in: event)
                : !shortcut.requiredModifiersAreDown(in: event)
            if released {
                state = .idle
                onCommit?()
            }

        case .latched(let mode, let shortcut):
            // A PRESS of any shortcut for this mode finishes the hands-free session.
            // Its paired release event arrives in .idle with the flag absent and is
            // ignored by the idle guard there.
            if let finishing = stoppingShortcuts(for: mode, startedWith: shortcut).first(where: {
                $0.isModifierOnly && code == $0.keyCode && $0.modifierIsDown(in: event)
                    && flags.intersection(HotkeyShortcut.relevantModifiers) == $0.modifiers
            }) {
                state = .releasing(shortcut: finishing)
                onCommit?()
            }

        case .releasing(let shortcut):
            guard !shortcut.isMouseButton else { return }
            if shortcut.isModifierOnly {
                guard code == shortcut.keyCode else { return }
                state = .idle
                // A fresh press of the same key means its release was never seen;
                // treat it as a new trigger instead of staying stuck forever.
                if shortcut.modifierIsDown(in: event) {
                    Self.log("trigger: missed release of \(shortcut.shortDisplay), recovered")
                    handleFlagsChanged(event)
                }
            } else if !shortcut.requiredModifiersAreDown(in: event) {
                state = .idle
            }
        }
    }

    func handleKeyDown(_ event: NSEvent) {
        switch state {
        case .idle:
            guard !event.isARepeat else { return }
            for (shortcut, mode) in candidates where shortcut.matchesKeyDown(event) {
                beginPending(mode: mode, shortcut: shortcut)
                return
            }
            return

        case .pending(_, let shortcut):
            if !shortcut.isMouseButton,
               !shortcut.isModifierOnly,
               event.keyCode == shortcut.keyCode,
               event.isARepeat { return }
            // A registered combination can supersede its pending modifier-only
            // shortcut. Other keys remain normal shortcuts and cancel the gesture.
            holdTimer?.cancel()
            state = .idle
            if !event.isARepeat, let candidate = candidates.first(where: { $0.0.matchesKeyDown(event) }) {
                beginPending(mode: candidate.1, shortcut: candidate.0)
            }

        case .active(_, let shortcut):
            if !shortcut.isMouseButton,
               !shortcut.isModifierOnly,
               event.keyCode == shortcut.keyCode,
               event.isARepeat { return }
            if event.keyCode == 53 { // Esc cancels
                state = .idle
                onAbort?()
            } else {
                // User started typing a shortcut mid-dictation; abort so we don't fight them.
                state = .idle
                onAbort?()
            }

        case .latched(let mode, let shortcut):
            if !event.isARepeat, let finishing = stoppingShortcuts(for: mode, startedWith: shortcut).first(where: { $0.matchesKeyDown(event) }) {
                state = .releasing(shortcut: finishing)
                onCommit?()
                return
            }
            // Hands-free survives typing and clicking around — only Esc cancels.
            if event.keyCode == 53 {
                state = .idle
                onAbort?()
            }
        case .releasing(let shortcut):
            // A fresh press of the same shortcut means its key-up was never seen.
            guard !event.isARepeat, shortcut.matchesKeyDown(event) else { return }
            Self.log("trigger: missed release of \(shortcut.shortDisplay), recovered")
            state = .idle
            handleKeyDown(event)
        }
    }

    func handleKeyUp(_ event: NSEvent) {
        switch state {
        case .pending(let mode, let shortcut):
            guard !shortcut.isMouseButton,
                  !shortcut.isModifierOnly,
                  event.keyCode == shortcut.keyCode else { return }
            completeTap(mode: mode, shortcut: shortcut)

        case .active(_, let shortcut):
            guard !shortcut.isMouseButton,
                  !shortcut.isModifierOnly,
                  event.keyCode == shortcut.keyCode else { return }
            state = .idle
            onCommit?()

        case .releasing(let shortcut):
            if !shortcut.isMouseButton, !shortcut.isModifierOnly, event.keyCode == shortcut.keyCode {
                state = .idle
            }

        case .idle, .latched:
            return
        }
    }

    func handleMouseDown(_ event: NSEvent) {
        switch state {
        case .idle:
            for (shortcut, mode) in candidates where shortcut.matchesMouseButton(event) {
                beginPending(mode: mode, shortcut: shortcut)
                return
            }

        case .pending(_, let shortcut):
            guard shortcut.isMouseButton else { return }
            guard !shortcut.matchesMouseButton(event) else { return }
            holdTimer?.cancel()
            state = .idle

        case .active(_, let shortcut):
            guard shortcut.isMouseButton else { return }
            if shortcut.matchesMouseButton(event) {
                // The button went down again, so its release was never seen. Finish the
                // held recording now rather than leaving it running with no way out.
                Self.log("trigger: missed release of \(shortcut.shortDisplay), finishing")
                state = .releasing(shortcut: shortcut)
                onCommit?()
                return
            }
            state = .idle
            onAbort?()

        case .latched(let mode, let shortcut):
            if let finishing = stoppingShortcuts(for: mode, startedWith: shortcut).first(where: { $0.matchesMouseButton(event) }) {
                Self.log("trigger: \(finishing.shortDisplay) finished hands-free")
                state = .releasing(shortcut: finishing)
                onCommit?()
            }

        case .releasing(let shortcut):
            // A new press of the same button means its mouse-up was never seen
            // (another app or a mouse utility swallowed it). Before this, the
            // monitor stayed in .releasing and every later click was ignored.
            guard shortcut.matchesMouseButton(event) else { return }
            Self.log("trigger: missed release of \(shortcut.shortDisplay), recovered")
            state = .idle
            handleMouseDown(event)
        }
    }

    func handleMouseUp(_ event: NSEvent) {
        switch state {
        case .pending(let mode, let shortcut):
            guard shortcut.matchesMouseButton(event) else { return }
            completeTap(mode: mode, shortcut: shortcut)

        case .active(_, let shortcut):
            guard shortcut.matchesMouseButton(event) else { return }
            state = .idle
            onCommit?()

        case .releasing(let shortcut):
            if shortcut.matchesMouseButton(event) { state = .idle }

        case .idle, .latched:
            return
        }
    }

    private func completeTap(mode: DictationMode, shortcut: HotkeyShortcut) {
        holdTimer?.cancel()
        if configProvider().tapToLockEnabled {
            Self.log("trigger: \(shortcut.shortDisplay) tap, hands-free start")
            state = .latched(mode: mode, shortcut: shortcut)
            onBegin?(mode, true)
        } else {
            Self.log("trigger: \(shortcut.shortDisplay) tap ignored (tap to lock is off)")
            state = .idle
        }
    }

    private func beginPending(mode: DictationMode, shortcut: HotkeyShortcut) {
        holdTimer?.cancel()
        state = .pending(mode: mode, shortcut: shortcut)
        let threshold = Double(configProvider().holdThresholdMs) / 1000.0
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .pending(let mode, let shortcut) = self.state {
                Self.log("trigger: \(shortcut.shortDisplay) held, push-to-talk start")
                self.state = .active(mode: mode, shortcut: shortcut)
                self.onBegin?(mode, false)
            }
        }
        holdTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + threshold, execute: work)
    }

    /// Deterministic headless coverage for mouse-shortcut persistence and the
    /// two live transitions that finish a held or hands-free recording.
    static func verifyAuxiliaryMouseButtonHandling() -> Bool {
        loggingEnabled = false
        defer { loggingEnabled = true }
        let middle = HotkeyShortcut(mouseButtonNumber: 2)
        let side = HotkeyShortcut(mouseButtonNumber: 3)
        guard middle.storedValue == "mouse:2",
              middle.display == "Middle Click",
              side.storedValue == "mouse:3",
              side.display == "Mouse Button 4",
              HotkeyShortcut(storedValue: middle.storedValue) == middle,
              HotkeyShortcut(storedValue: side.storedValue) == side,
              HotkeyShortcut(storedValue: "mouse:1") == nil,
              let sideDown = syntheticMouseEvent(type: .otherMouseDown, buttonNumber: 3),
              let sideUp = syntheticMouseEvent(type: .otherMouseUp, buttonNumber: 3),
              let otherUp = syntheticMouseEvent(type: .otherMouseUp, buttonNumber: 4) else {
            return false
        }

        let monitor = HotkeyMonitor()
        var commits = 0
        monitor.onCommit = { commits += 1 }

        monitor.state = .active(mode: .dictate, shortcut: side)
        monitor.handleMouseUp(sideUp)
        guard commits == 1 else { return false }

        monitor.state = .latched(mode: .dictate, shortcut: side)
        monitor.handleMouseDown(sideDown)
        guard commits == 2 else { return false }

        monitor.state = .active(mode: .dictate, shortcut: side)
        monitor.handleMouseUp(otherUp)
        guard commits == 2 else { return false }

        // Begin paths: a quick middle click starts hands-free.
        guard let middleDown = syntheticMouseEvent(type: .otherMouseDown, buttonNumber: 2),
              let middleUp = syntheticMouseEvent(type: .otherMouseUp, buttonNumber: 2) else { return false }
        var config = Config()
        config.dictationHotkey = middle.storedValue
        config.tapToLockEnabled = true
        let starter = HotkeyMonitor(configProvider: { config })
        var begins = 0
        var finishes = 0
        starter.onBegin = { _, _ in begins += 1 }
        starter.onCommit = { finishes += 1 }
        starter.handleMouseDown(middleDown)
        starter.handleMouseUp(middleUp)
        guard begins == 1, case .latched = starter.state else { return false }

        // The app refused that start (still finishing the last one, paused, ...)
        // and reset the monitor. The very next click must start, not "finish".
        starter.resetState()
        starter.handleMouseDown(middleDown)
        starter.handleMouseUp(middleUp)
        guard begins == 2, finishes == 0 else { return false }

        // A finishing click whose mouse-up never arrives must not kill the trigger.
        starter.handleMouseDown(middleDown)
        guard finishes == 1, case .releasing = starter.state else { return false }
        starter.handleMouseDown(middleDown)
        starter.handleMouseUp(middleUp)
        guard begins == 3 else { return false }

        // A held recording whose mouse-up was missed finishes on the next press.
        starter.state = .active(mode: .dictate, shortcut: middle)
        starter.handleMouseDown(middleDown)
        guard finishes == 2, case .releasing = starter.state else { return false }
        starter.handleMouseUp(middleUp)
        guard case .idle = starter.state else { return false }
        return true
    }

    private static func syntheticMouseEvent(type: CGEventType, buttonNumber: Int) -> NSEvent? {
        guard let button = CGMouseButton(rawValue: UInt32(buttonNumber)),
              let cgEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: .zero,
            mouseButton: button
        ) else { return nil }
        cgEvent.setIntegerValueField(CGEventField.mouseEventButtonNumber, value: Int64(buttonNumber))
        return NSEvent(cgEvent: cgEvent)
    }

}
