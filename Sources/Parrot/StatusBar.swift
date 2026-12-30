import AppKit
import ParrotCore

final class StatusBarController {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private weak var delegate: AppDelegate?
    private var statusMenuItem: NSMenuItem!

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

        statusMenuItem = NSMenuItem(title: "Initializing...", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        let recItem = NSMenuItem(title: "Toggle Recording", action: #selector(onToggleRecording), keyEquivalent: "")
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

        if let conflict = delegate.systemShortcutConflict {
            let warnItem = NSMenuItem(title: "⚠ \(conflict)", action: nil, keyEquivalent: "")
            warnItem.isEnabled = false
            menu.addItem(warnItem)
        }

        // Recent History (last 3 inline to copy, rest in submenu with Correct...)
        let history = delegate.currentConfig.history
        if !history.isEmpty {
            menu.addItem(.separator())
            for entry in history.prefix(3) {
                let item = NSMenuItem(
                    title: "  \(Self.truncate(entry.text, max: 38))",
                    action: #selector(onCopyHistory(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry
                menu.addItem(item)
            }

            let historySub = NSMenu()
            for entry in history.prefix(20) {
                let entryMenu = NSMenu()
                let copyItem = NSMenuItem(title: "Copy", action: #selector(onCopyHistory(_:)), keyEquivalent: "")
                copyItem.target = self
                copyItem.representedObject = entry
                entryMenu.addItem(copyItem)

                let correctItem = NSMenuItem(title: "Correct & Learn...", action: #selector(onCorrectHistory(_:)), keyEquivalent: "")
                correctItem.target = self
                correctItem.representedObject = entry
                entryMenu.addItem(correctItem)

                let row = NSMenuItem(title: Self.truncate(entry.text, max: 44), action: nil, keyEquivalent: "")
                row.submenu = entryMenu
                historySub.addItem(row)
            }
            historySub.addItem(.separator())
            let clearItem = NSMenuItem(title: "Clear History", action: #selector(onClearHistory), keyEquivalent: "")
            clearItem.target = self
            historySub.addItem(clearItem)

            let moreHistoryItem = NSMenuItem(title: "History & Correct", action: nil, keyEquivalent: "")
            moreHistoryItem.submenu = historySub
            menu.addItem(moreHistoryItem)
        }

        menu.addItem(.separator())

        // Polish toggle
        let polishItem = NSMenuItem(
            title: delegate.currentConfig.polishEnabled ? "Polish: On" : "Polish: Off",
            action: #selector(onTogglePolish),
            keyEquivalent: ""
        )
        polishItem.target = self
        menu.addItem(polishItem)

        // Polish Model submenu
        let polishModelMenu = NSMenu()
        for (label, repoId) in AppConfig.polishModelOptions {
            let item = NSMenuItem(title: label, action: #selector(onSelectPolishModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = repoId
            item.state = (delegate.currentConfig.polishModel == repoId) ? .on : .off
            polishModelMenu.addItem(item)
        }
        let polishModelItem = NSMenuItem(title: "Polish Model", action: nil, keyEquivalent: "")
        polishModelItem.submenu = polishModelMenu
        menu.addItem(polishModelItem)

        // Streaming toggle
        let streamItem = NSMenuItem(
            title: delegate.currentConfig.streamingEnabled ? "Streaming: On" : "Streaming: Off",
            action: #selector(onToggleStreaming),
            keyEquivalent: ""
        )
        streamItem.target = self
        menu.addItem(streamItem)

        // Formatting submenu
        let formatMenu = NSMenu()
        let spacingItem = NSMenuItem(
            title: "CJK-Latin Spacing",
            action: #selector(onToggleCJKSpacing),
            keyEquivalent: ""
        )
        spacingItem.target = self
        spacingItem.state = delegate.currentConfig.cjkLatinSpacing ? .on : .off
        formatMenu.addItem(spacingItem)

        let stopItem = NSMenuItem(
            title: "Omit Final Period",
            action: #selector(onToggleOmitFinalStop),
            keyEquivalent: ""
        )
        stopItem.target = self
        stopItem.state = delegate.currentConfig.omitFinalStop ? .on : .off
        formatMenu.addItem(stopItem)

        let voiceTagItem = NSMenuItem(
            title: "Voice Tag (<voice>)",
            action: #selector(onToggleVoiceTag),
            keyEquivalent: ""
        )
        voiceTagItem.target = self
        voiceTagItem.state = delegate.currentConfig.voiceTagEnabled ? .on : .off
        formatMenu.addItem(voiceTagItem)

        let formatItem = NSMenuItem(title: "Formatting", action: nil, keyEquivalent: "")
        formatItem.submenu = formatMenu
        menu.addItem(formatItem)

        // Vocabulary submenu
        let vocabMenu = NSMenu()
        let addVocab = NSMenuItem(title: "Add Word...", action: #selector(onAddVocabulary), keyEquivalent: "")
        addVocab.target = self
        vocabMenu.addItem(addVocab)
        if !delegate.currentConfig.vocabulary.isEmpty {
            vocabMenu.addItem(.separator())
            for word in delegate.currentConfig.vocabulary {
                let item = NSMenuItem(title: "Remove \"\(word)\"", action: #selector(onRemoveVocabulary(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = word
                vocabMenu.addItem(item)
            }
        }
        let vocabTitle = delegate.currentConfig.vocabulary.isEmpty
            ? "Vocabulary"
            : "Vocabulary (\(delegate.currentConfig.vocabulary.count))"
        let vocabItem = NSMenuItem(title: vocabTitle, action: nil, keyEquivalent: "")
        vocabItem.submenu = vocabMenu
        menu.addItem(vocabItem)

        // Corrections submenu
        let corrMenu = NSMenu()
        let addCorr = NSMenuItem(title: "Add Rule...", action: #selector(onAddCorrection), keyEquivalent: "")
        addCorr.target = self
        corrMenu.addItem(addCorr)
        if !delegate.currentConfig.corrections.isEmpty {
            corrMenu.addItem(.separator())
            for rule in delegate.currentConfig.corrections {
                let item = NSMenuItem(
                    title: "Remove: \(rule.heard) → \(rule.meant)",
                    action: #selector(onRemoveCorrection(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = rule
                corrMenu.addItem(item)
            }
        }
        let corrTitle = delegate.currentConfig.corrections.isEmpty
            ? "Corrections"
            : "Corrections (\(delegate.currentConfig.corrections.count))"
        let corrItem = NSMenuItem(title: corrTitle, action: nil, keyEquivalent: "")
        corrItem.submenu = corrMenu
        menu.addItem(corrItem)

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

        // Model submenu
        let modelMenu = NSMenu()
        for family in AppConfig.modelFamilies {
            for variant in family.variants {
                let label = "\(family.name) (\(variant.name))"
                let item = NSMenuItem(title: label, action: #selector(onSelectModel(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = variant.repoId
                item.state = (delegate.currentConfig.model == variant.repoId) ? .on : .off
                modelMenu.addItem(item)
            }
            if family.name != AppConfig.modelFamilies.last?.name {
                modelMenu.addItem(.separator())
            }
        }
        let modelItem = NSMenuItem(title: "Model", action: nil, keyEquivalent: "")
        modelItem.submenu = modelMenu
        menu.addItem(modelItem)

        let hkTitle = "Hotkey: \(delegate.currentConfig.hotkeyDisplayString)"
        let hkItem = NSMenuItem(title: hkTitle, action: nil, keyEquivalent: "")
        hkItem.isEnabled = false
        menu.addItem(hkItem)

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
    @objc private func onTogglePolish() { delegate?.togglePolish() }
    @objc private func onSelectPolishModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        delegate?.selectPolishModel(id)
    }
    @objc private func onSelectHotkeyMode(_ sender: NSMenuItem) {
        guard let mode = sender.representedObject as? String else { return }
        delegate?.selectHotkeyMode(mode)
    }
    @objc private func onToggleStreaming() { delegate?.toggleStreaming() }
    @objc private func onToggleCJKSpacing() { delegate?.toggleCJKSpacing() }
    @objc private func onToggleOmitFinalStop() { delegate?.toggleOmitFinalStop() }
    @objc private func onToggleVoiceTag() { delegate?.toggleVoiceTag() }
    @objc private func onCopyHistory(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        delegate?.copyHistoryEntry(entry)
    }
    @objc private func onCorrectHistory(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        delegate?.correctHistoryEntry(entry)
    }
    @objc private func onClearHistory() { delegate?.clearHistory() }
    @objc private func onAddVocabulary() { delegate?.promptAddVocabulary() }
    @objc private func onRemoveVocabulary(_ sender: NSMenuItem) {
        guard let word = sender.representedObject as? String else { return }
        delegate?.removeVocabulary(word)
    }
    @objc private func onAddCorrection() { delegate?.promptAddCorrection() }
    @objc private func onRemoveCorrection(_ sender: NSMenuItem) {
        guard let rule = sender.representedObject as? Correction else { return }
        delegate?.removeCorrection(rule)
    }
    @objc private func onSelectLanguage(_ sender: NSMenuItem) {
        guard let lang = sender.representedObject as? String else { return }
        delegate?.selectLanguage(lang)
    }
    @objc private func onSelectModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        delegate?.selectModel(id)
    }
    @objc private func onCheckForUpdates() { AutoUpdater.shared.checkForUpdates() }
    @objc private func onQuit() { NSApp.terminate(nil) }

    private static func truncate(_ text: String, max: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        guard singleLine.count > max else { return singleLine }
        return String(singleLine.prefix(max - 1)) + "…"
    }
}
