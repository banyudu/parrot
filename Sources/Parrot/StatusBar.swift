import AppKit
import ParrotCore

final class StatusBarController {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private weak var delegate: AppDelegate?
    private var statusMenuItem: NSMenuItem!
    private var currentStatusText = "Initializing..."

    init(delegate: AppDelegate) {
        self.delegate = delegate

        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Parrot")
            img?.isTemplate = true
            button.image = img
        }

        rebuildMenu()
    }

    func setStatus(_ text: String) {
        currentStatusText = text
        statusMenuItem?.title = text
    }

    func setRecording(_ recording: Bool) {
        updateIcon(recording ? "waveform.circle.fill" : "waveform")
    }

    func setLoading(_ loading: Bool) {
        updateIcon(loading ? "ellipsis.circle" : "waveform")
    }

    private func updateIcon(_ name: String) {
        guard let button = statusItem.button else { return }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Parrot")
        img?.isTemplate = true
        button.image = img
    }

    func rebuildMenu() {
        guard let delegate else { return }
        let menu = NSMenu()

        statusMenuItem = NSMenuItem(title: currentStatusText, action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        let recItem = NSMenuItem(
            title: "Toggle Recording (\(delegate.currentConfig.hotkeyDisplayString))",
            action: #selector(onToggleRecording),
            keyEquivalent: ""
        )
        recItem.target = self
        menu.addItem(recItem)

        if let unfinished = delegate.unfinished {
            let snippet = Self.truncate(unfinished.previewText.isEmpty ? "cancelled recording" : unfinished.previewText, max: 32)
            let recoverItem = NSMenuItem(
                title: "↩ Recover: \(snippet)",
                action: #selector(onRecoverUnfinished),
                keyEquivalent: ""
            )
            recoverItem.target = self
            menu.addItem(recoverItem)
        }

        if let suggestion = delegate.pendingLearnSuggestion, let first = suggestion.lessons.first {
            let learnTitle = "💡 Remember: \"\(Self.truncate(first.heard, max: 16))\" → \"\(Self.truncate(first.meant, max: 16))\""
            let learnItem = NSMenuItem(title: learnTitle, action: #selector(onAcceptPendingLearn), keyEquivalent: "")
            learnItem.target = self
            menu.addItem(learnItem)
        }

        if let conflict = delegate.systemShortcutConflict {
            let warnItem = NSMenuItem(title: "⚠ \(conflict)", action: nil, keyEquivalent: "")
            warnItem.isEnabled = false
            menu.addItem(warnItem)
        }

        // Recent History (last 5 inline to copy; full editor in Settings -> History)
        let history = delegate.currentConfig.history
        if !history.isEmpty {
            menu.addItem(.separator())
            for entry in history.prefix(5) {
                let item = NSMenuItem(
                    title: Self.truncate(entry.text, max: 42),
                    action: #selector(onCopyHistory(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry
                menu.addItem(item)
            }

            let openHistoryItem = NSMenuItem(
                title: "History & Correct…",
                action: #selector(onOpenHistorySettings),
                keyEquivalent: ""
            )
            openHistoryItem.target = self
            menu.addItem(openHistoryItem)
        }

        menu.addItem(.separator())

        // Quick toggles
        let polishItem = NSMenuItem(
            title: delegate.currentConfig.polishEnabled ? "Polish: On" : "Polish: Off",
            action: #selector(onTogglePolish),
            keyEquivalent: ""
        )
        polishItem.target = self
        menu.addItem(polishItem)

        let streamItem = NSMenuItem(
            title: delegate.currentConfig.streamingEnabled ? "Streaming Preview: On" : "Streaming Preview: Off",
            action: #selector(onToggleStreaming),
            keyEquivalent: ""
        )
        streamItem.target = self
        menu.addItem(streamItem)

        let dictTitle = "Dictionary (\(delegate.currentConfig.vocabulary.count) words · \(delegate.currentConfig.corrections.count) rules)…"
        let dictItem = NSMenuItem(title: dictTitle, action: #selector(onOpenDictionarySettings), keyEquivalent: "")
        dictItem.target = self
        menu.addItem(dictItem)

        // Microphone submenu
        let micMenu = NSMenu()
        let defaultMic = NSMenuItem(title: "System Default", action: #selector(onSelectMicrophone(_:)), keyEquivalent: "")
        defaultMic.target = self
        defaultMic.representedObject = ""
        defaultMic.state = delegate.currentConfig.preferredInputDeviceUID.isEmpty ? .on : .off
        micMenu.addItem(defaultMic)
        let devices = AudioRecorder.availableInputDevices()
        if !devices.isEmpty {
            micMenu.addItem(.separator())
            for dev in devices {
                let suffix = dev.isDefault ? " (Default)" : ""
                let item = NSMenuItem(title: dev.name + suffix, action: #selector(onSelectMicrophone(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = dev.uid
                item.state = (delegate.currentConfig.preferredInputDeviceUID == dev.uid) ? .on : .off
                micMenu.addItem(item)
            }
        }
        let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        micItem.submenu = micMenu
        menu.addItem(micItem)

        // Language submenu
        let langMenu = NSMenu()
        let currentLang = delegate.currentConfig.language
        for (label, value) in AppConfig.languageOptions {
            let item = NSMenuItem(title: label, action: #selector(onSelectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = (currentLang == value) ? .on : .off
            langMenu.addItem(item)
        }
        let langItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        langItem.submenu = langMenu
        menu.addItem(langItem)

        let modeMenu = NSMenu()
        let modes: [(String, String)] = [
            ("Smart (Tap + Hold)", "smart"),
            ("Toggle", "toggle"),
            ("Hold (Push-to-Talk)", "hold"),
        ]
        for (label, value) in modes {
            let item = NSMenuItem(title: label, action: #selector(onSelectHotkeyMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = (delegate.currentConfig.hotkeyMode == value) ? .on : .off
            modeMenu.addItem(item)
        }
        let modeItem = NSMenuItem(title: "Hotkey Mode", action: nil, keyEquivalent: "")
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(onOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateItem = NSMenuItem(title: "Check for Updates...", action: #selector(onCheckForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Parrot", action: #selector(onQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func onToggleRecording() { delegate?.toggleRecording() }
    @objc private func onRecoverUnfinished() { delegate?.recoverUnfinished() }
    @objc private func onAcceptPendingLearn() { delegate?.acceptPendingLearnSuggestion() }
    @objc private func onTogglePolish() { delegate?.togglePolish() }
    @objc private func onSelectHotkeyMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        delegate?.selectHotkeyMode(mode)
    }
    @objc private func onToggleStreaming() { delegate?.toggleStreaming() }
    @objc private func onSelectMicrophone(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        delegate?.selectMicrophone(uid)
    }
    @objc private func onCopyHistory(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        delegate?.copyHistoryEntry(entry)
    }
    @objc private func onOpenSettings() { delegate?.openSettings(tab: .general) }
    @objc private func onOpenHistorySettings() { delegate?.openSettings(tab: .history) }
    @objc private func onOpenDictionarySettings() { delegate?.openSettings(tab: .dictionary) }
    @objc private func onSelectLanguage(_ sender: NSMenuItem) {
        guard let lang = sender.representedObject as? String else { return }
        delegate?.selectLanguage(lang)
    }
    @objc private func onCheckForUpdates() { AutoUpdater.shared.checkForUpdates() }
    @objc private func onQuit() { NSApp.terminate(nil) }

    private static func truncate(_ text: String, max: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        guard singleLine.count > max else { return singleLine }
        return String(singleLine.prefix(max - 1)) + "…"
    }
}
