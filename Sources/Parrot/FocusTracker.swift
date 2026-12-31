import AppKit
import ApplicationServices
import Carbon
import ParrotCore

struct AppContextSnapshot: Sendable {
    let appName: String
    let windowTitle: String
    let nearbyText: String
}

struct FocusTarget {
    let app: NSRunningApplication
    let element: AXUIElement

    func restore() -> Bool {
        guard !app.isTerminated else {
            NSLog("[Focus] Cannot restore terminated application")
            return false
        }

        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            app.activate()
            for _ in 0..<10 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                    break
                }
                usleep(20_000)
            }
        }

        let result = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard result == .success else {
            NSLog("[Focus] Cannot restore focused element in %@ (error %d)", app.localizedName ?? "?", result.rawValue)
            return false
        }

        return NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
    }
}

final class FocusTracker {
    /// Caps AX IPC so a hung application can never stall Parrot.
    private static let systemWide: AXUIElement = {
        let el = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(el, 0.4)
        return el
    }()

    private(set) var target: FocusTarget?
    private(set) var capturedApp: NSRunningApplication?
    private(set) var delivery: Delivery = .insertAndKeepCopy

    /// Wakes accessibility in Electron/Chromium apps asynchronously while the user speaks.
    static func prepare() {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        _ = systemWide
        Task.detached(priority: .utility) {
            let app = AXUIElementCreateApplication(pid)
            for _ in 0..<8 {
                var focused: AnyObject?
                let start = Date()
                let status = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
                if status == .success || Date().timeIntervalSince(start) > 0.35 {
                    return
                }
                var role: AnyObject?
                _ = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    func capture() {
        _ = Self.systemWide
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            NSLog("[Focus] No frontmost application")
            target = nil
            capturedApp = nil
            delivery = .copyOnly
            return
        }
        capturedApp = frontApp

        guard AXIsProcessTrusted() else {
            target = nil
            delivery = .copyOnly
            return
        }

        let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)
        var focusedValue: AnyObject?
        let asked = Date()
        let result = AXUIElementCopyAttributeValue(
            appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue
        )
        var element: AXUIElement?
        if result == .success, let value = focusedValue {
            element = (value as! AXUIElement)
        } else if Date().timeIntervalSince(asked) <= 0.35 {
            var sysFocused: AnyObject?
            if AXUIElementCopyAttributeValue(Self.systemWide, kAXFocusedUIElementAttribute as CFString, &sysFocused) == .success,
               let value = sysFocused {
                element = (value as! AXUIElement)
            }
        }

        if let element {
            target = FocusTarget(app: frontApp, element: element)
        } else {
            NSLog("[Focus] Cannot get focused element from %@ (error %d)", frontApp.localizedName ?? "?", result.rawValue)
            target = nil
        }

        let hasWindow = Self.attribute(appElement, kAXFocusedWindowAttribute) != nil
        let snapshot = element.map(Self.describe)
        if IsSecureEventInputEnabled() {
            delivery = .copyOnly
        } else {
            delivery = FocusPolicy.decide(
                focus: snapshot,
                bundleID: frontApp.bundleIdentifier,
                hasFocusedWindow: hasWindow
            )
        }
    }

    /// Re-evaluates delivery policy right before final text injection (e.g., after Electron AX wakes up).
    func resolveDelivery() -> Delivery {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
            return .copyOnly
        }
        if let target {
            let appElement = AXUIElementCreateApplication(target.app.processIdentifier)
            let hasWindow = Self.attribute(appElement, kAXFocusedWindowAttribute) != nil
            return FocusPolicy.decide(
                focus: Self.describe(target.element),
                bundleID: target.app.bundleIdentifier,
                hasFocusedWindow: hasWindow
            )
        }
        guard let app = capturedApp ?? NSWorkspace.shared.frontmostApplication else {
            return .copyOnly
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var focusedValue: AnyObject?
        let element: AXUIElement? = AXUIElementCopyAttributeValue(
            appElement, kAXFocusedUIElementAttribute as CFString, &focusedValue
        ) == .success ? (focusedValue as! AXUIElement) : nil
        if let element {
            target = FocusTarget(app: app, element: element)
        }
        let hasWindow = Self.attribute(appElement, kAXFocusedWindowAttribute) != nil
        return FocusPolicy.decide(
            focus: element.map(Self.describe),
            bundleID: app.bundleIdentifier,
            hasFocusedWindow: hasWindow
        )
    }

    /// Captures non-sensitive context (app name, window title, text near caret) for dynamic ASR biasing.
    /// Safe to run off the main thread once `app` and `element` are handed over.
    static func captureContext(app: NSRunningApplication?, element: AXUIElement?) -> AppContextSnapshot? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(), let app else { return nil }
        let appName = app.localizedName ?? ""
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var windowTitle = ""
        if let win = attribute(appElement, kAXFocusedWindowAttribute) {
            windowTitle = (attribute(win as! AXUIElement, kAXTitleAttribute) as? String) ?? ""
        }

        var nearby = ""
        if let element, let fullText = readTextValue(of: element) {
            let cursorOffset = caretUTF16Location(of: element)
            nearby = ContextTerms.extractNearby(fullText: fullText, cursorUTF16Offset: cursorOffset, radius: 320)
        }
        guard !appName.isEmpty || !windowTitle.isEmpty || !nearby.isEmpty else { return nil }
        return AppContextSnapshot(appName: appName, windowTitle: windowTitle, nearbyText: nearby)
    }

    /// Reads the text value of an accessible element, refusing password/secure fields.
    static func readTextValue(of element: AXUIElement) -> String? {
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }
        if (attribute(element, kAXSubroleAttribute) as? String) == "AXSecureTextField" {
            return nil
        }
        guard let role = attribute(element, kAXRoleAttribute) as? String,
              FocusPolicy.textRoles.contains(role) || role == "AXWebArea" || role == "AXGroup" else {
            return nil
        }
        return attribute(element, kAXValueAttribute) as? String
    }

    private static func caretUTF16Location(of element: AXUIElement) -> Int? {
        guard let rangeRef = attribute(element, kAXSelectedTextRangeAttribute) else { return nil }
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &cfRange), cfRange.location >= 0 else {
            return nil
        }
        return cfRange.location
    }

    private static func describe(_ element: AXUIElement) -> FocusSnapshot {
        FocusSnapshot(
            role: attribute(element, kAXRoleAttribute) as? String,
            subrole: attribute(element, kAXSubroleAttribute) as? String,
            isValueSettable: isSettable(element, kAXValueAttribute),
            isSelectedTextSettable: isSettable(element, kAXSelectedTextAttribute),
            hasSelectedTextRange: attribute(element, kAXSelectedTextRangeAttribute) != nil,
            isEnabled: (attribute(element, kAXEnabledAttribute) as? Bool) ?? true
        )
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    func restore() -> Bool {
        guard let target else { return false }
        return target.restore()
    }

    func cursorRect() -> CGRect? {
        guard let target else {
            NSLog("[Focus] cursorRect: no target")
            return nil
        }

        if let rect = caretBounds(target.element) {
            NSLog("[Focus] cursorRect: got caret bounds")
            return rect
        }

        if let rect = elementRect(target.element) {
            NSLog("[Focus] cursorRect: got element rect")
            return rect
        }

        if let rect = focusedWindowRect(target.app) {
            NSLog("[Focus] cursorRect: fell back to window rect")
            return rect
        }

        NSLog("[Focus] cursorRect: all methods failed")
        return nil
    }

    private func caretBounds(_ element: AXUIElement) -> CGRect? {
        var rangeValue: AnyObject?
        let rangeOK = AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &rangeValue
        )
        guard rangeOK == .success, let range = rangeValue else { return nil }

        var boundsValue: AnyObject?
        let boundsOK = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            range,
            &boundsValue
        )
        guard boundsOK == .success, let bv = boundsValue else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(bv as! AXValue, .cgRect, &rect) else { return nil }
        return axRectToScreen(rect)
    }

    private func elementRect(_ element: AXUIElement) -> CGRect? {
        var posValue: AnyObject?
        var sizeValue: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success
        else { return nil }

        var pos = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }

        return axRectToScreen(CGRect(origin: pos, size: size))
    }

    private func focusedWindowRect(_ app: NSRunningApplication) -> CGRect? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var windowValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            appElement, kAXFocusedWindowAttribute as CFString, &windowValue
        ) == .success else { return nil }

        let window = windowValue as! AXUIElement
        return elementRect(window)
    }

    private func axRectToScreen(_ axRect: CGRect) -> CGRect {
        let screenH = NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
        return CGRect(
            x: axRect.origin.x,
            y: screenH - axRect.origin.y - axRect.height,
            width: axRect.width,
            height: axRect.height
        )
    }

    func clear() {
        target = nil
        capturedApp = nil
        delivery = .insertAndKeepCopy
    }
}
