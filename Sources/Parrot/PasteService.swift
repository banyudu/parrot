import AppKit
import Carbon
import ParrotCore

enum PasteService {
    enum DeliveryOutcome: Equatable {
        case inserted
        case copied
    }

    private static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private static var borrowed: (items: [NSPasteboardItem], changeCount: Int)?

    /// True while a temporary dictation promise is still on the pasteboard awaiting restore.
    static var isLending: Bool {
        borrowed?.changeCount == NSPasteboard.general.changeCount
    }

    static func deliver(
        _ text: String,
        delivery: Delivery,
        copyToClipboard: Bool = false,
        focusTarget: FocusTarget? = nil,
        completion: @escaping (DeliveryOutcome) -> Void = { _ in }
    ) {
        let pb = NSPasteboard.general
        let effectiveDelivery: Delivery = (copyToClipboard || !AXIsProcessTrusted() || IsSecureEventInputEnabled())
            ? .copyOnly
            : delivery

        guard effectiveDelivery != .copyOnly else {
            pb.emptyForThisMac()
            pb.setString(text, forType: .string)
            completion(.copied)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            if let focusTarget, !focusTarget.restore() {
                pb.emptyForThisMac()
                pb.setString(text, forType: .string)
                completion(.copied)
                return
            }

            if effectiveDelivery == .insertAndKeepCopy {
                pasteAndWatch(text, on: pb, completion: completion)
                return
            }

            if canSnapshotWithoutPrompt(pb) {
                lend(text, on: pb)
                simulatePaste()
            } else {
                pb.emptyForThisMac()
                pb.setString(text, forType: .string)
                pb.setData(Data(), forType: transientType)
                simulatePaste()
            }
            completion(.inserted)
        }
    }

    static func paste(_ text: String, copyToClipboard: Bool = false, focusTarget: FocusTarget? = nil) {
        deliver(text, delivery: .insert, copyToClipboard: copyToClipboard, focusTarget: focusTarget)
    }

    /// Copies text locally (never synced to other devices via Universal Clipboard).
    static func copyLocal(_ text: String) {
        let pb = NSPasteboard.general
        pb.emptyForThisMac()
        pb.setString(text, forType: .string)
    }

    private static func canSnapshotWithoutPrompt(_ pb: NSPasteboard) -> Bool {
        if #available(macOS 15.4, *) {
            return pb.accessBehavior == .alwaysAllow
        }
        return true
    }

    private static func lend(_ text: String, on pb: NSPasteboard) {
        let old: [NSPasteboardItem]
        if let existing = borrowed, existing.changeCount == pb.changeCount {
            old = existing.items
        } else {
            old = snapshotClipboard(pb) ?? []
        }

        let promise = TextPromise(text)
        pb.emptyForThisMac()
        pb.writeObjects([promise.item(marked: transientType)])
        let ours = pb.changeCount
        borrowed = (old, ours)

        Task { @MainActor in
            // Give apps (including ones that read the clipboard twice) time to claim the promise.
            try? await Task.sleep(nanoseconds: 700_000_000)
            if !promise.wasTaken {
                for _ in 0..<100 where !promise.wasTaken && pb.changeCount == ours {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            guard pb.changeCount == ours else { return }
            borrowed = nil
            let isSecret = old.contains { $0.types.contains(concealedType) }
            if !promise.wasTaken || isSecret {
                pb.emptyForThisMac()
            } else {
                pb.clearContents()
            }
            if !promise.wasTaken {
                // Materialize plain text so it survives if Parrot exits.
                pb.setString(text, forType: .string)
            } else if !old.isEmpty {
                pb.writeObjects(old)
            }
        }
    }

    private static func pasteAndWatch(
        _ text: String,
        on pb: NSPasteboard,
        completion: @escaping (DeliveryOutcome) -> Void
    ) {
        let promise = TextPromise(text)
        pb.emptyForThisMac()
        pb.writeObjects([promise.item(marked: transientType)])
        let ours = pb.changeCount
        simulatePaste()

        Task { @MainActor in
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 10_000_000)
                if promise.wasTaken {
                    completion(.inserted)
                    return
                }
            }
            // Nobody claimed the pasteboard within 600ms; materialize plain text so the user can press Cmd+V.
            if pb.changeCount == ours {
                pb.emptyForThisMac()
                pb.setString(text, forType: .string)
            }
            completion(.copied)
        }
    }

    private static func restore(_ focusTarget: FocusTarget?) -> Bool {
        guard let focusTarget else { return true }
        return focusTarget.restore()
    }

    private static func snapshotClipboard(_ pb: NSPasteboard) -> [NSPasteboardItem]? {
        guard let items = pb.pasteboardItems else { return [] }
        var copied: [NSPasteboardItem] = []
        for original in items {
            let item = NSPasteboardItem()
            var hasData = false
            for type in original.types {
                if let data = original.data(forType: type) {
                    item.setData(data, forType: type)
                    hasData = true
                }
            }
            if !hasData { return nil }
            copied.append(item)
        }
        return copied
    }

    private static func restoreClipboard(_ pb: NSPasteboard, items: [NSPasteboardItem]) {
        pb.clearContents()
        if !items.isEmpty {
            pb.writeObjects(items)
        }
    }

    static func ensureAccessibility() {
        if !AXIsProcessTrusted() {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [key: true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
        }
    }

    @discardableResult
    static func typeText(_ text: String, focusTarget: FocusTarget? = nil) -> Bool {
        guard !text.isEmpty else { return true }
        guard restore(focusTarget) else { return false }

        let src = CGEventSource(stateID: .hidSystemState)
        for scalar in text.unicodeScalars {
            let chars = [UniChar(scalar.value)]
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            else { continue }
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: chars)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: chars)
            down.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.ownEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.ownEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    @discardableResult
    static func deleteBackward(count: Int, focusTarget: FocusTarget? = nil) -> Bool {
        guard count > 0 else { return true }
        guard restore(focusTarget) else { return false }

        let src = CGEventSource(stateID: .hidSystemState)
        for _ in 0..<count {
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0x33, keyDown: false)
            else { continue }
            down.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.ownEventTag)
            up.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.ownEventTag)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        return true
    }

    @discardableResult
    static func replaceText(from oldText: String, to newText: String, focusTarget: FocusTarget? = nil) -> Bool {
        let commonLen = zip(oldText, newText).prefix(while: { $0 == $1 }).count
        let deleteCount = oldText.count - commonLen
        let appendStr = String(newText.dropFirst(commonLen))
        guard restore(focusTarget) else { return false }
        deleteBackward(count: deleteCount)
        typeText(appendStr)
        return true
    }

    private static func simulatePaste() {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true),
              let up   = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        else { return }

        down.flags = .maskCommand
        up.flags   = .maskCommand
        down.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.ownEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.ownEventTag)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }
}

private extension NSPasteboard {
    /// Prevents dictated text from syncing to nearby devices over Universal Clipboard.
    func emptyForThisMac() {
        prepareForNewContents(with: .currentHostOnly)
    }
}

private final class TextPromise: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private(set) var wasTaken = false

    init(_ text: String) {
        self.text = text
    }

    func item(marked mark: NSPasteboard.PasteboardType) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.string])
        item.setData(Data(), forType: mark)
        return item
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        wasTaken = true
        item.setString(text, forType: type)
    }
}
