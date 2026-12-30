import AppKit
import Carbon
import ParrotCore

final class HotkeyManager {
    /// Tag stamped onto Parrot's own synthetic CGEvents so the event tap ignores them.
    static let ownEventTag: Int64 = 0x5041_5252_4F54 // "PARROT"

    /// NX_SYSDEFINED has no named CGEventType in Swift.
    private static let systemDefinedType = CGEventType(rawValue: 14)!

    private var hotKeyRef: EventHotKeyRef?
    private var carbonHandlerRef: EventHandlerRef?
    private var globalMonitor: Any?
    private var localMonitor: Any?

    private let lock = NSLock()
    private var tap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var accessibilityPollTimer: Timer?

    private var modifierKeyCode: UInt16?
    private var modifierFlagMask: CGEventFlags = []
    private var modifierIsDown = false
    private var detector = TapDetector()
    private var isRecordingState = false
    private var isCancellableState = false

    private var onAction: ((TapDetector.Action) -> Void)?
    private var onPressed: (() -> Void)?
    private var onReleased: (() -> Void)?
    private(set) var pressedEventTimestamp: TimeInterval?

    func setState(isRecording: Bool, isCancellable: Bool) {
        lock.lock()
        isRecordingState = isRecording
        isCancellableState = isCancellable
        lock.unlock()
    }

    func registerModifierTap(
        keyCode: UInt16,
        mode: TapDetector.Mode,
        onAction: @escaping (TapDetector.Action) -> Void
    ) {
        unregister()
        lock.lock()
        self.onAction = onAction
        self.modifierKeyCode = keyCode
        self.modifierFlagMask = Self.cgModifierFlag(for: keyCode)
        self.modifierIsDown = false
        self.detector = TapDetector(mode: mode, startsWithOneTap: true)
        lock.unlock()

        if !startEventTap() {
            // Fallback to NSEvent monitors until Accessibility permission is granted.
            installFallbackModifierMonitor(keyCode: keyCode)
            startAccessibilityPoll()
        }
    }

    func register(
        keyCode: UInt32,
        modifiers: UInt32,
        mode: TapDetector.Mode = .smart,
        onAction: @escaping (TapDetector.Action) -> Void
    ) {
        if kModifierKeyCodes.contains(UInt16(keyCode)) && modifiers == 0 {
            registerModifierTap(keyCode: UInt16(keyCode), mode: mode, onAction: onAction)
        } else {
            unregister()
            lock.lock()
            self.onAction = onAction
            self.modifierKeyCode = nil
            self.modifierFlagMask = []
            lock.unlock()
            registerCarbonHotkey(
                keyCode: keyCode,
                modifiers: modifiers,
                onPressed: { [weak self] in
                    let recording = self?.lock.withLock { self?.isRecordingState ?? false } ?? false
                    onAction(recording ? .finish : .start)
                },
                onReleased: mode == .hold ? { [weak self] in
                    let recording = self?.lock.withLock { self?.isRecordingState ?? false } ?? false
                    if recording { onAction(.finish) }
                } : nil
            )
            // Still install event tap for Esc cancellation when Accessibility is granted.
            if !startEventTap() {
                startAccessibilityPoll()
            }
        }
    }

    func register(
        keyCode: UInt32,
        modifiers: UInt32,
        onPressed: @escaping () -> Void,
        onReleased: (() -> Void)? = nil
    ) {
        unregister()
        self.onPressed = onPressed
        self.onReleased = onReleased

        if kModifierKeyCodes.contains(UInt16(keyCode)) && modifiers == 0 {
            registerModifierKey(keyCode: UInt16(keyCode))
        } else {
            registerCarbonHotkey(keyCode: keyCode, modifiers: modifiers, onPressed: onPressed, onReleased: onReleased)
        }
    }

    func registerMediaKey(
        nxKeyType: Int,
        mode: TapDetector.Mode = .smart,
        onAction: @escaping (TapDetector.Action) -> Void
    ) {
        registerMediaKey(
            nxKeyType: nxKeyType,
            onPressed: { [weak self] in
                let recording = self?.lock.withLock { self?.isRecordingState ?? false } ?? false
                onAction(recording ? .finish : .start)
            },
            onReleased: mode == .hold ? { [weak self] in
                let recording = self?.lock.withLock { self?.isRecordingState ?? false } ?? false
                if recording { onAction(.finish) }
            } : nil
        )
        lock.lock()
        self.onAction = onAction
        lock.unlock()
        if !startEventTap() {
            startAccessibilityPoll()
        }
    }

    func registerMediaKey(
        nxKeyType: Int,
        onPressed: @escaping () -> Void,
        onReleased: (() -> Void)? = nil
    ) {
        unregister()
        self.onPressed = onPressed
        self.onReleased = onReleased

        let target = nxKeyType
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard event.subtype.rawValue == 8 else { return }
            let nxKey = Int((event.data1 & 0x7FFF_0000) >> 16)
            guard nxKey == target else { return }
            let keyState = (event.data1 & 0x0000_FF00) >> 8
            if keyState == 0x0A {
                self?.pressedEventTimestamp = event.timestamp
                self?.onPressed?()
            } else if keyState == 0x0B {
                self?.onReleased?()
            }
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .systemDefined, handler: handler)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .systemDefined) { event in
            handler(event)
            return event
        }
    }

    func unregister() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = nil

        if let ref = hotKeyRef { UnregisterEventHotKey(ref); hotKeyRef = nil }
        if let ref = carbonHandlerRef { RemoveEventHandler(ref); carbonHandlerRef = nil }
        _globalCarbonPressedHandler = nil
        _globalCarbonReleasedHandler = nil

        removeFallbackMonitors()
        stopEventTap()

        lock.lock()
        onAction = nil
        modifierKeyCode = nil
        modifierFlagMask = []
        modifierIsDown = false
        detector.reset()
        lock.unlock()

        onPressed = nil
        onReleased = nil
        pressedEventTimestamp = nil
    }

    deinit { unregister() }

    // MARK: - CGEventTap (interference-aware modifier + Esc cancel)

    @discardableResult
    private func startEventTap() -> Bool {
        let alreadyRunning = lock.withLock { tap != nil }
        if alreadyRunning { return true }
        guard AXIsProcessTrusted() else { return false }

        let types: [CGEventType] = [
            .flagsChanged,
            .keyDown,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            Self.systemDefinedType,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<HotkeyManager>.fromOpaque(info).takeUnretainedValue()
                return me.handleTapEvent(type, event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        lock.withLock { tap = port }
        removeFallbackMonitors()

        let thread = Thread { [weak self] in
            guard let self else { return }
            let source = CFMachPortCreateRunLoopSource(nil, port, 0)
            let loop = CFRunLoopGetCurrent()
            self.lock.withLock { self.tapRunLoop = loop }
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            CFRunLoopRun()
        }
        thread.name = "parrot.trigger"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    private func stopEventTap() {
        let (port, loop) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            defer {
                tap = nil
                tapRunLoop = nil
                modifierIsDown = false
            }
            return (tap, tapRunLoop)
        }
        if let port { CFMachPortInvalidate(port) }
        if let loop { CFRunLoopStop(loop) }
    }

    private func startAccessibilityPoll() {
        accessibilityPollTimer?.invalidate()
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if self.startEventTap() {
                timer.invalidate()
                self.accessibilityPollTimer = nil
            }
        }
    }

    private func removeFallbackMonitors() {
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
    }

    /// Returns true to swallow the event (e.g. Esc while recording/processing).
    private func handleTapEvent(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ tap }) {
                CGEvent.tapEnable(tap: port, enable: true)
            }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.ownEventTag {
            return false
        }
        if type == Self.systemDefinedType, NSEvent(cgEvent: event)?.subtype.rawValue != 8 {
            return false
        }

        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let now = ProcessInfo.processInfo.systemUptime

        let result: (action: TapDetector.Action?, swallow: Bool, scheduleHeld: Bool, callback: ((TapDetector.Action) -> Void)?) = lock.withLock {
            let cb = onAction
            if type == .keyDown, code == 53, isCancellableState {
                _ = detector.handle(.interference, at: now, isRecording: isRecordingState)
                return (.cancel, true, false, cb)
            }

            guard let targetCode = modifierKeyCode else {
                return (nil, false, false, cb)
            }

            if type == .flagsChanged, !modifierIsDown {
                // Under Secure Event Input (password fields / Secure Keyboard Entry terminals),
                // macOS hides non-modifier keys, so Cmd+V looks like a bare Cmd tap.
                // Degrade non-Fn triggers to double-tap automatically.
                let isFn = targetCode == 0x3F
                detector.startsWithOneTap = isFn || !IsSecureEventInputEnabled()
            }

            let wasDown = modifierIsDown
            let input: TapDetector.Input?
            if targetCode == 0x3F, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type) {
                input = nil
            } else if type == .flagsChanged, code == Int64(targetCode) {
                let allMods: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift, .maskSecondaryFn]
                let nowDown = event.flags.contains(modifierFlagMask)
                modifierIsDown = nowDown
                if nowDown == wasDown {
                    input = nil
                } else if !nowDown {
                    input = .up
                } else {
                    input = event.flags.intersection(allMods) == modifierFlagMask ? .down : .interference
                }
            } else {
                input = .interference
            }

            guard let input else { return (nil, false, false, cb) }
            let action = detector.handle(input, at: now, isRecording: isRecordingState)
            if action == .start {
                pressedEventTimestamp = now
            }
            let justPressedClean = !wasDown && modifierIsDown && detector.startsWithOneTap && detector.mode != .toggle
            return (action, false, justPressedClean, cb)
        }

        if let action = result.action, let cb = result.callback {
            cb(action)
        }

        if result.scheduleHeld {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + TapDetector.holdStart) { [weak self] in
                guard let self else { return }
                let heldNow = ProcessInfo.processInfo.systemUptime
                let (action, cb): (TapDetector.Action?, ((TapDetector.Action) -> Void)?) = self.lock.withLock {
                    let action = self.detector.handle(.held, at: heldNow, isRecording: self.isRecordingState)
                    if action == .start {
                        self.pressedEventTimestamp = heldNow
                    }
                    return (action, self.onAction)
                }
                if let action, let cb {
                    cb(action)
                }
            }
        }

        return result.swallow
    }

    private func installFallbackModifierMonitor(keyCode: UInt16) {
        let targetFlag = modifierFlag(for: keyCode) ?? []
        let handler: (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == keyCode else { return }
            let now = event.timestamp
            let (action, cb): (TapDetector.Action?, ((TapDetector.Action) -> Void)?) = self.lock.withLock {
                let nowDown = event.modifierFlags.contains(targetFlag)
                let wasDown = self.modifierIsDown
                self.modifierIsDown = nowDown
                guard nowDown != wasDown else { return (nil, nil) }
                let input: TapDetector.Input = nowDown ? .down : .up
                let action = self.detector.handle(input, at: now, isRecording: self.isRecordingState)
                if action == .start { self.pressedEventTimestamp = now }
                return (action, self.onAction)
            }
            if let action, let cb { cb(action) }
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handler)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            handler(event)
            return event
        }
    }

    private static func cgModifierFlag(for keyCode: UInt16) -> CGEventFlags {
        switch keyCode {
        case 0x36, 0x37: return .maskCommand
        case 0x38, 0x3C: return .maskShift
        case 0x3A, 0x3D: return .maskAlternate
        case 0x3B, 0x3E: return .maskControl
        case 0x3F:       return .maskSecondaryFn
        default:         return []
        }
    }

    // MARK: - Carbon

    private func registerCarbonHotkey(
        keyCode: UInt32,
        modifiers: UInt32,
        onPressed: @escaping () -> Void,
        onReleased: (() -> Void)?
    ) {
        _globalCarbonPressedHandler = { [weak self] timestamp in
            self?.pressedEventTimestamp = timestamp
            onPressed()
        }
        _globalCarbonReleasedHandler = onReleased

        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]

        InstallEventHandler(
            GetApplicationEventTarget(),
            _carbonHotkeyCallback,
            2, &eventTypes, nil,
            &carbonHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: 0x5052_5254, id: 1) // "PRRT"
        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    // MARK: - Modifier-only

    private func registerModifierKey(keyCode: UInt16) {
        let targetKeyCode = keyCode
        let targetFlag = modifierFlag(for: keyCode) ?? []

        let handler: (NSEvent) -> Void = { [weak self] event in
            guard event.keyCode == targetKeyCode else { return }
            if event.modifierFlags.contains(targetFlag) {
                self?.pressedEventTimestamp = event.timestamp
                self?.onPressed?()
            } else {
                self?.onReleased?()
            }
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handler)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            handler(event)
            return event
        }
    }
}

private var _globalCarbonPressedHandler: ((TimeInterval) -> Void)?
private var _globalCarbonReleasedHandler: (() -> Void)?

private func _carbonHotkeyCallback(
    _: EventHandlerCallRef?, _ event: EventRef?, _: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    switch Int(GetEventKind(event)) {
    case kEventHotKeyPressed:  _globalCarbonPressedHandler?(GetEventTime(event))
    case kEventHotKeyReleased: _globalCarbonReleasedHandler?()
    default: break
    }
    return noErr
}

/// Checks macOS system settings that may conflict with the chosen trigger modifier.
enum SystemKeys {
    static func dictationUses(keyCode: UInt16) -> Bool {
        guard let flag = modifierBit(for: keyCode),
              CFPreferencesCopyAppValue("AppleDictationAutoEnable" as CFString, "com.apple.HIToolbox" as CFString) as? Int == 1,
              let keys = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any],
              let entry = keys["164"] as? [String: Any], (entry["enabled"] as? Bool) == true,
              let value = entry["value"] as? [String: Any], value["type"] as? String == "modifier",
              let first = (value["parameters"] as? [NSNumber])?.first
        else { return false }
        return (first.uint64Value & flag) != 0
    }

    static var reactsToFn: Bool {
        (CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString) as? Int ?? 0) != 0
    }

    private static func modifierBit(for keyCode: UInt16) -> UInt64? {
        switch keyCode {
        case 0x36, 0x37: return CGEventFlags.maskCommand.rawValue
        case 0x3A, 0x3D: return CGEventFlags.maskAlternate.rawValue
        case 0x3B, 0x3E: return CGEventFlags.maskControl.rawValue
        case 0x3F:       return CGEventFlags.maskSecondaryFn.rawValue
        default:         return nil
        }
    }
}
