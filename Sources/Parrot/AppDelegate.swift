import AppKit
import ParrotCore

struct UnfinishedDictation {
    let samples: [Float]
    let completedRaw: [String]
    let completedPolished: [String]
    let previewText: String

    /// Approximate word weight so a tiny accidental cancel does not overwrite a long one.
    var weight: Int {
        max(TextNormalizer.wordCount(previewText), samples.count / 4_000)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = AppConfig.load()
    private let recorder = AudioRecorder()
    private let overlay = OverlayPanel()
    private let asr = ASRBridge()
    private let hotkey = HotkeyManager()
    private let polisher = TextPolisher()
    private let editObserver = EditObserver()
    private var statusBar: StatusBarController!
    private var settingsWindowController: SettingsWindowController?

    private let focusTracker = FocusTracker()
    private var levelTimer: Timer?
    private var isStreaming = false
    private var isProcessing = false
    private var isStoppingRecording = false
    private var isDelivering = false
    private var isNextWaiting = false
    private var maxDurationTimer: Timer?

    private var displayedText = ""
    private var confirmedRaw = ""
    private var sessionGeneration = 0
    private var sessionContextTerms: [String] = []
    private var sessionSamplesForStorage: [Float] = []

    // Long-recording segmentation (for non-streaming batch mode)
    private var segmentTask: Task<Void, Never>?
    private var segmentedSampleOffset = 0
    private var completedSegments: [(raw: String, polished: String)] = []

    // Unfinished recovery (retained in memory for 5 minutes after Esc cancel or error)
    private(set) var unfinished: UnfinishedDictation?
    private var unfinishedTimer: Timer?
    private let unfinishedRetentionSeconds: TimeInterval = 5 * 60
    private(set) var pendingLearnSuggestion: EditObserver.Suggestion?

    // Memory pressure & idle offload
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var pendingMemoryOffload = false
    private var idleTimer: Timer?
    private var pendingRecordingStart = false
    private var preloadAudioBuffer: [[Float]] = []
    private let bufferLock = NSLock()
    private var pendingTranscription: (samples: [Float], prefixRaw: [String])?

    private let maxRecordingSeconds: TimeInterval = 600

    var isCancellable: Bool {
        (recorder.isRecording || isProcessing) && !isDelivering
    }

    var isSettled: Bool {
        !recorder.isRecording && !isProcessing && !isNextWaiting && unfinished == nil && !PasteService.isLending
    }

    var activeVocabulary: [String] {
        guard config.contextBiasingEnabled else { return config.vocabulary }
        return ContextTerms.mergeContext(dynamic: sessionContextTerms, staticVocabulary: config.vocabulary)
    }

    var asrStatusSummary: String {
        switch asr.state {
        case .idle: return "Idle (offloaded)"
        case .downloading(let pct): return "Downloading… \(Int(pct))%"
        case .loading: return "Loading…"
        case .ready: return "Ready — \(config.modelLabel)"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    var polishStatusSummary: String {
        guard config.polishEnabled else { return "Disabled" }
        switch polisher.state {
        case .idle: return "Idle"
        case .loading: return "Loading…"
        case .ready: return "Ready"
        case .error(let msg): return "Error: \(msg)"
        }
    }

    private var recordingModeHint: String {
        switch config.tapMode {
        case .smart: return "Tap/Hold · Esc"
        case .toggle: return "Tap stop · Esc"
        case .hold: return "Release · Esc"
        }
    }

    var systemShortcutConflict: String? {
        guard !config.hotkeyIsMediaKey, config.hotkeyModifiers == 0 else { return nil }
        let code = UInt16(config.hotkeyKeyCode)
        if SystemKeys.dictationUses(keyCode: code) {
            return "macOS Dictation also uses \(config.hotkeyDisplayString)"
        }
        if code == 0x3F && SystemKeys.reactsToFn {
            return "macOS uses Fn for input source / emoji"
        }
        return nil
    }

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        ModelMemory.configure()
        installMainEditMenu()
        statusBar = StatusBarController(delegate: self)
        settingsWindowController = SettingsWindowController(delegate: self)

        recorder.onLost = { [weak self] in
            guard let self, self.recorder.isRecording else { return }
            self.stopAndTranscribe()
        }

        memoryPressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        memoryPressureSource?.setEventHandler { [weak self] in
            self?.handleMemoryPressure()
        }
        memoryPressureSource?.resume()

        asr.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .idle:
                self.statusBar.setStatus("Idle")
                self.statusBar.setLoading(false)
                self.settingsWindowController?.refreshIfVisible()
            case .downloading(let pct):
                self.statusBar.setStatus("Downloading ASR... \(Int(pct))%")
                self.statusBar.setLoading(true)
                self.settingsWindowController?.refreshIfVisible()
            case .loading:
                self.statusBar.setStatus("Loading ASR model...")
                self.statusBar.setLoading(true)
                self.settingsWindowController?.refreshIfVisible()
            case .ready:
                self.updateStatusText()
                self.settingsWindowController?.refreshIfVisible()
                if self.pendingRecordingStart && self.recorder.isRecording {
                    self.pendingRecordingStart = false
                    self.overlay.showRecording(modeHint: self.recordingModeHint)
                    self.activateLiveASR()
                } else if let pending = self.pendingTranscription {
                    self.pendingTranscription = nil
                    self.transcribePendingSamples(pending.samples, prefixRaw: pending.prefixRaw)
                } else if !self.recorder.isRecording && !self.isProcessing {
                    self.resetIdleTimer()
                }
            case .error(let msg):
                self.statusBar.setStatus("ASR error: \(msg)")
                self.statusBar.setLoading(false)
                self.settingsWindowController?.refreshIfVisible()
                if self.pendingRecordingStart {
                    self.pendingRecordingStart = false
                    self.drainBufferAndCleanup()
                } else if let pending = self.pendingTranscription {
                    self.pendingTranscription = nil
                    self.keepUnfinished(
                        samples: pending.samples,
                        completedRaw: pending.prefixRaw,
                        completedPolished: [],
                        preview: Segmenter.join(pending.prefixRaw)
                    )
                    self.finishSession()
                    self.overlay.showError("ASR error: \(msg)")
                }
            }
        }

        polisher.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .loading:
                self.statusBar.setStatus("Loading polish model...")
            case .ready:
                self.updateStatusText()
            case .error(let msg):
                NSLog("[Polish] Model error: %@", msg)
                self.updateStatusText()
            case .idle:
                break
            }
            self.settingsWindowController?.refreshIfVisible()
        }

        PasteService.ensureAccessibility()
        bindHotkey()
        AutoUpdater.shared.isGoodMomentToRestart = { [weak self] in
            self?.isSettled ?? true
        }
        AutoUpdater.shared.checkOnLaunch()

        asr.start(
            model: config.model,
            customModelDirectory: config.effectiveCustomASRDirectory,
            useHFMirror: config.useHFMirror
        )
        if config.polishEnabled {
            polisher.loadModel(config.polishModel, useHFMirror: config.useHFMirror)
        }
    }

    /// Wires standard Cmd+C/V/X/A/Z menu items so text fields inside Settings work in an `.accessory` app.
    private func installMainEditMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Parrot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        asr.waitForIdle {
            DispatchQueue.main.async {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        idleTimer?.invalidate()
        maxDurationTimer?.invalidate()
        unfinishedTimer?.invalidate()
        memoryPressureSource?.cancel()
        segmentTask?.cancel()
        editObserver.cancel()
        if recorder.isRecording {
            _ = recorder.stopReturningSamples()
        }
        hotkey.unregister()
        asr.stop()
        polisher.unload(clearPrefixes: true)
    }

    // MARK: - Idle offload & memory pressure

    private func handleMemoryPressure() {
        if recorder.isRecording || isProcessing {
            pendingMemoryOffload = true
            return
        }
        NSLog("[Memory] System memory pressure warning — offloading models immediately")
        offloadModels()
    }

    private func resetIdleTimer() {
        idleTimer?.invalidate()
        if pendingMemoryOffload && !recorder.isRecording && !isProcessing {
            pendingMemoryOffload = false
            offloadModels()
            return
        }
        let minutes = config.idleOffloadMinutes
        guard minutes > 0 else { return }
        idleTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: false) { [weak self] _ in
            self?.offloadModels()
        }
    }

    private func cancelIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    private func offloadModels() {
        guard !recorder.isRecording && !isProcessing else { return }
        NSLog("[Idle] Offloading models after %d min idle", config.idleOffloadMinutes)
        asr.stop()
        polisher.unload()
        ModelMemory.releaseCachedBuffers(reason: "Idle offload")
        statusBar.setStatus("Standby — models offloaded")
        statusBar.setLoading(false)
    }

    private func activateLiveASR() {
        if asr.supportsStreaming && config.streamingEnabled {
            let lang = config.language.isEmpty ? nil : config.language
            resetTypingState(clearFocus: false)

            let gen = sessionGeneration
            asr.startStream(language: lang) { [weak self] confirmed, provisional in
                guard let self, self.sessionGeneration == gen else { return }
                self.handleStreamUpdate(confirmed: confirmed, provisional: provisional)
            }

            bufferLock.lock()
            let buffered = preloadAudioBuffer
            preloadAudioBuffer.removeAll()
            bufferLock.unlock()

            recorder.onSamples = { [weak self] samples in
                self?.asr.feedSamples(samples)
            }

            for chunk in buffered {
                asr.feedSamples(chunk)
            }

            isStreaming = true
        } else {
            recorder.onSamples = nil
            isStreaming = false
            drainBufferAndCleanup()
            startSegmentLoop(generation: sessionGeneration)
        }
    }

    private func transcribePendingSamples(_ samples: [Float], prefixRaw: [String] = []) {
        isProcessing = true
        syncHotkeyState()
        overlay.showProcessing(stage: "Transcribing…")
        let lang = config.language.isEmpty ? nil : config.language
        let gen = sessionGeneration
        if config.collectTrainingSamples {
            sessionSamplesForStorage = samples
        }
        if samples.isEmpty {
            let combined = Segmenter.join(prefixRaw).trimmingCharacters(in: .whitespacesAndNewlines)
            if combined.isEmpty {
                overlay.hide()
                finishSession()
            } else {
                polishAndDeliver(raw: combined, generation: gen)
            }
            return
        }
        asr.transcribe(samples: samples, language: lang, vocabulary: activeVocabulary) { [weak self] result in
            guard let self, self.sessionGeneration == gen else { return }
            switch result {
            case .success(let text):
                let combined = Segmenter.join(prefixRaw + [text])
                let trimmed = combined.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.overlay.hide()
                    self.finishSession()
                } else {
                    self.polishAndDeliver(raw: trimmed, generation: gen)
                }
            case .failure:
                self.keepUnfinished(
                    samples: samples,
                    completedRaw: prefixRaw,
                    completedPolished: [],
                    preview: Segmenter.join(prefixRaw)
                )
                self.finishSession()
                self.overlay.showError("Transcription failed")
            }
        }
    }

    private func drainBufferAndCleanup() {
        bufferLock.lock()
        preloadAudioBuffer.removeAll()
        bufferLock.unlock()
    }

    // MARK: - Recording

    func toggleRecording(startupTrace: RecordingStartupTrace? = nil) {
        if recorder.isRecording || isNextWaiting {
            stopAndTranscribe()
        } else {
            startRecording(startupTrace: startupTrace ?? RecordingStartupTrace())
        }
    }

    private func startRecording(startupTrace trace: RecordingStartupTrace) {
        if isProcessing {
            // Queue next dictation so user can start speaking right after the previous one finishes.
            isNextWaiting = true
            syncHotkeyState()
            overlay.showNotice("Next dictation queued…", duration: 1.5)
            return
        }
        guard !recorder.isRecording else { return }

        trace.mark("Recording start on main thread; ASR state=\(asr.state)")
        editObserver.cancel()
        cancelIdleTimer()
        polisher.forgetSession()
        segmentedSampleOffset = 0
        completedSegments = []
        sessionContextTerms = []
        sessionSamplesForStorage = []
        segmentTask?.cancel()
        segmentTask = nil
        isStoppingRecording = false
        isDelivering = false

        focusTracker.capture()
        FocusTracker.prepare()
        trace.mark("Focus captured")
        overlay.setAnchor(focusTracker.cursorRect())
        trace.mark("Cursor anchor resolved")

        if config.contextBiasingEnabled {
            let capturedApp = focusTracker.capturedApp
            let capturedElement = focusTracker.target?.element
            let contextGen = sessionGeneration + 1
            Task.detached(priority: .utility) { [weak self] in
                guard let snapshot = FocusTracker.captureContext(app: capturedApp, element: capturedElement) else { return }
                let terms = ContextTerms.extract(
                    appName: snapshot.appName,
                    windowTitle: snapshot.windowTitle,
                    nearbyText: snapshot.nearbyText,
                    limit: 20
                )
                guard !terms.isEmpty else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.sessionGeneration == contextGen else { return }
                    self.sessionContextTerms = terms
                }
            }
        }

        let modelReady = asr.state == .ready

        if !modelReady {
            switch asr.state {
            case .idle, .error:
                asr.start(
                    model: config.model,
                    customModelDirectory: config.effectiveCustomASRDirectory,
                    useHFMirror: config.useHFMirror
                )
            case .loading, .downloading:
                break
            default:
                break
            }
            if config.polishEnabled && polisher.state == .idle {
                polisher.loadModel(config.polishModel, useHFMirror: config.useHFMirror)
            }
        }
        trace.mark("Model reload requests dispatched")

        do {
            if !modelReady {
                resetTypingState(clearFocus: false)
                pendingRecordingStart = true
                bufferLock.lock()
                preloadAudioBuffer.removeAll()
                bufferLock.unlock()
                recorder.onSamples = { [weak self] samples in
                    guard let self else { return }
                    self.bufferLock.lock()
                    self.preloadAudioBuffer.append(samples)
                    self.bufferLock.unlock()
                }
                isStreaming = false
            } else if asr.supportsStreaming && config.streamingEnabled {
                let lang = config.language.isEmpty ? nil : config.language
                resetTypingState(clearFocus: false)
                let gen = sessionGeneration
                var receivedFirstUpdate = false

                asr.startStream(language: lang) { [weak self] confirmed, provisional in
                    guard let self, self.sessionGeneration == gen else { return }
                    if !receivedFirstUpdate {
                        receivedFirstUpdate = true
                        trace.mark("First streaming text update")
                    }
                    self.handleStreamUpdate(confirmed: confirmed, provisional: provisional)
                }
                recorder.onSamples = { [weak self] samples in
                    self?.asr.feedSamples(samples)
                }
                isStreaming = true
            } else {
                recorder.onSamples = nil
                isStreaming = false
                resetTypingState(clearFocus: false)
            }
            trace.mark("Audio routing and streaming setup complete")

            try recorder.start(preferredDeviceUID: config.preferredInputDeviceUID, startupTrace: trace)
            trace.mark("Microphone startup complete")
            SoundFeedback.play(.start, enabled: config.soundFeedbackEnabled)
            if modelReady {
                overlay.showRecording(modeHint: recordingModeHint, startupTrace: trace)
            } else {
                overlay.showWakingModel("Waking model… (listening)")
            }
            trace.mark("Recording overlay ordered front")
            statusBar.setRecording(true)
            startLevelFeed(startupTrace: trace)
            syncHotkeyState()
            scheduleMaxDurationStop(generation: sessionGeneration)
            if modelReady && !isStreaming {
                startSegmentLoop(generation: sessionGeneration)
            }
            trace.mark("Recording startup finished")
        } catch {
            trace.mark("Recording startup failed")
            overlay.showError("Microphone unavailable")
            pendingRecordingStart = false
            syncHotkeyState()
            NSLog("[Rec] %@", error.localizedDescription)
        }
    }

    private func scheduleMaxDurationStop(generation gen: Int) {
        maxDurationTimer?.invalidate()
        maxDurationTimer = Timer.scheduledTimer(withTimeInterval: maxRecordingSeconds, repeats: false) { [weak self] _ in
            guard let self, self.sessionGeneration == gen, self.recorder.isRecording else { return }
            NSLog("[Rec] Reached max duration (%.0fs); finishing recording", self.maxRecordingSeconds)
            self.stopAndTranscribe()
        }
    }

    // MARK: - Long-recording segmentation (batch mode)

    private func startSegmentLoop(generation gen: Int) {
        segmentTask?.cancel()
        segmentTask = Task { @MainActor [weak self] in
            let segmenter = Segmenter()
            while let self, !Task.isCancelled, self.recorder.isRecording, self.sessionGeneration == gen {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard !Task.isCancelled, self.recorder.isRecording, self.sessionGeneration == gen else { break }
                guard self.asr.state == .ready else { continue }

                let pending = self.recorder.samples(from: self.segmentedSampleOffset)
                guard let cut = segmenter.cut(in: pending[...]), cut > 0 else { continue }
                let slice = Array(pending[..<cut])
                self.segmentedSampleOffset += cut

                let raw = await self.transcribeSamplesAsync(slice)
                guard !Task.isCancelled, self.sessionGeneration == gen else { break }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                let polished = await self.polishIfEnabledAsync(trimmed)
                guard !Task.isCancelled, self.sessionGeneration == gen else { break }
                self.completedSegments.append((raw: trimmed, polished: polished))

                let preview = self.formatOutput(Segmenter.join(self.completedSegments.map(\.polished)))
                self.overlay.updateText(preview, provisional: "")
            }
        }
    }

    private func transcribeSamplesAsync(_ samples: [Float]) async -> String {
        let lang = config.language.isEmpty ? nil : config.language
        let vocab = activeVocabulary
        return await withCheckedContinuation { cont in
            asr.transcribe(samples: samples, language: lang, vocabulary: vocab) { result in
                switch result {
                case .success(let text): cont.resume(returning: text)
                case .failure: cont.resume(returning: "")
                }
            }
        }
    }

    private func polishIfEnabledAsync(_ text: String) async -> String {
        guard config.polishEnabled, polisher.state == .ready else {
            return TextNormalizer.stripFillers(text)
        }
        let lang = config.language.isEmpty ? nil : config.language
        let vocab = activeVocabulary
        return await withCheckedContinuation { cont in
            polisher.polish(text, language: lang, vocabulary: vocab) { polished in
                cont.resume(returning: polished)
            }
        }
    }

    // MARK: - Streaming HUD preview (never mutates target input field mid-speech)

    private func handleStreamUpdate(confirmed: String, provisional: String) {
        confirmedRaw = confirmed
        let desired = (confirmed + provisional).trimmingCharacters(in: .whitespacesAndNewlines)
        if desired != displayedText {
            displayedText = desired
            overlay.updateText(confirmed, provisional: provisional)
        }
    }

    // MARK: - Cancel / TakeBack / Recover

    /// Called when an accidental shortcut chord (e.g. Right Cmd + C) triggered a start.
    private func takeBackRecording() {
        if isNextWaiting {
            isNextWaiting = false
            syncHotkeyState()
            return
        }
        guard recorder.isRecording else { return }
        abortCurrentSession(saveUnfinished: false)
    }

    /// Called on Esc during recording or processing. Preserves audio for 5 minutes for recovery.
    func cancelCurrentDictation() {
        isNextWaiting = false
        guard isCancellable else {
            syncHotkeyState()
            return
        }
        abortCurrentSession(saveUnfinished: true)
        SoundFeedback.play(.cancel, enabled: config.soundFeedbackEnabled)
        overlay.showNotice("Cancelled (recover from menu bar)", duration: 1.8)
    }

    private func abortCurrentSession(saveUnfinished: Bool) {
        maxDurationTimer?.invalidate()
        maxDurationTimer = nil
        stopLevelFeed()
        segmentTask?.cancel()
        segmentTask = nil

        let wasRecording = recorder.isRecording
        let samples = wasRecording ? recorder.stopReturningSamples() : (pendingTranscription?.samples ?? [])
        let pendingPrefix = pendingTranscription?.prefixRaw ?? []
        pendingTranscription = nil
        pendingRecordingStart = false
        drainBufferAndCleanup()
        statusBar.setRecording(false)

        if isStreaming {
            asr.cancelStream()
        }

        let savedCompletedRaw = completedSegments.isEmpty ? pendingPrefix : completedSegments.map(\.raw)
        let preview = displayedText.isEmpty
            ? Segmenter.join(completedSegments.isEmpty ? pendingPrefix : completedSegments.map(\.polished))
            : displayedText

        if saveUnfinished {
            let remaining = Array(samples.dropFirst(min(segmentedSampleOffset, samples.count)))
            keepUnfinished(
                samples: remaining,
                completedRaw: savedCompletedRaw,
                completedPolished: completedSegments.map(\.polished),
                preview: preview
            )
        }

        isProcessing = false
        isStoppingRecording = false
        isDelivering = false
        isStreaming = false
        completedSegments = []
        segmentedSampleOffset = 0
        sessionSamplesForStorage = []
        resetTypingState()
        overlay.hide()
        syncHotkeyState()
        resetIdleTimer()
    }

    private func keepUnfinished(
        samples: [Float],
        completedRaw: [String],
        completedPolished: [String],
        preview: String
    ) {
        let hasPreview = !TextNormalizer.stripFillers(preview).isEmpty || !completedRaw.isEmpty
        let hasSpeech = samples.count >= 16_000 && Loudness.containsSpeech(samples, frames: 10)
        guard hasPreview || hasSpeech else { return }

        let candidate = UnfinishedDictation(
            samples: samples,
            completedRaw: completedRaw,
            completedPolished: completedPolished,
            previewText: preview
        )
        if let existing = unfinished, candidate.weight < 20, existing.weight > 3 * candidate.weight {
            return
        }
        unfinished = candidate
        unfinishedTimer?.invalidate()
        unfinishedTimer = Timer.scheduledTimer(withTimeInterval: unfinishedRetentionSeconds, repeats: false) { [weak self] _ in
            self?.unfinished = nil
            self?.statusBar.rebuildMenu()
        }
        statusBar.rebuildMenu()
    }

    func recoverUnfinished() {
        guard !recorder.isRecording, !isProcessing, let saved = unfinished else { return }
        unfinished = nil
        unfinishedTimer?.invalidate()
        unfinishedTimer = nil
        statusBar.rebuildMenu()

        cancelIdleTimer()
        polisher.forgetSession()
        focusTracker.capture()
        FocusTracker.prepare()
        overlay.setAnchor(focusTracker.cursorRect())
        isProcessing = true
        syncHotkeyState()
        overlay.showProcessing(stage: "Recovering…")
        if config.collectTrainingSamples {
            sessionSamplesForStorage = saved.samples
        }

        sessionGeneration += 1
        let gen = sessionGeneration

        if asr.state != .ready {
            if case .idle = asr.state {
                asr.start(
                    model: config.model,
                    customModelDirectory: config.effectiveCustomASRDirectory,
                    useHFMirror: config.useHFMirror
                )
            } else if case .error = asr.state {
                asr.start(
                    model: config.model,
                    customModelDirectory: config.effectiveCustomASRDirectory,
                    useHFMirror: config.useHFMirror
                )
            }
            if config.polishEnabled && polisher.state == .idle {
                polisher.loadModel(config.polishModel, useHFMirror: config.useHFMirror)
            }
            pendingTranscription = (samples: saved.samples, prefixRaw: saved.completedRaw)
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let tailRaw = saved.samples.isEmpty ? "" : await self.transcribeSamplesAsync(saved.samples)
            guard self.sessionGeneration == gen else { return }
            let combinedRaw = Segmenter.join(saved.completedRaw + [tailRaw]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combinedRaw.isEmpty else {
                self.overlay.hide()
                self.finishSession()
                return
            }
            self.polishAndDeliver(raw: combinedRaw, generation: gen)
        }
    }

    // MARK: - Stop & finish

    private func stopAndTranscribe() {
        if isNextWaiting {
            isNextWaiting = false
            syncHotkeyState()
            return
        }
        guard recorder.isRecording, !isStoppingRecording else { return }
        isStoppingRecording = true
        maxDurationTimer?.invalidate()
        maxDurationTimer = nil
        stopLevelFeed()
        statusBar.setRecording(false)
        SoundFeedback.play(.stop, enabled: config.soundFeedbackEnabled)
        overlay.showProcessing(stage: "Transcribing…")
        isProcessing = true
        syncHotkeyState()

        // Give the last syllable 150ms to arrive if the user has not paused yet.
        let tailPreview = recorder.samples(from: segmentedSampleOffset)
        let graceDelay: TimeInterval = Loudness.hasGoneQuiet(tailPreview) ? 0 : 0.15

        let stopGen = sessionGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + graceDelay) { [weak self] in
            guard let self, self.sessionGeneration == stopGen, self.isStoppingRecording else { return }
            self.isStoppingRecording = false
            self.finalizeStop()
        }
    }

    private func finalizeStop() {
        let allSamples = recorder.stopReturningSamples()
        let runningSegmentTask = segmentTask
        segmentTask = nil
        if config.collectTrainingSamples {
            sessionSamplesForStorage = allSamples
        }

        let wasBuffering = pendingRecordingStart
        pendingRecordingStart = false
        drainBufferAndCleanup()

        if isStreaming {
            sessionGeneration += 1
            asr.cancelStream()

            guard !allSamples.isEmpty else {
                finishSession()
                overlay.hide()
                return
            }

            let lang = config.language.isEmpty ? nil : config.language
            let gen = sessionGeneration
            asr.transcribe(samples: allSamples, language: lang, vocabulary: activeVocabulary) { [weak self] result in
                guard let self, self.sessionGeneration == gen else { return }
                switch result {
                case .success(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.confirmedRaw = trimmed
                    if trimmed.isEmpty {
                        self.overlay.hide()
                        self.finishSession()
                    } else {
                        self.polishAndDeliver(raw: trimmed, generation: gen)
                    }
                case .failure:
                    self.keepUnfinished(samples: allSamples, completedRaw: [], completedPolished: [], preview: self.displayedText)
                    self.finishSession()
                    self.overlay.showError("Transcription failed")
                }
            }
        } else if wasBuffering || asr.state != .ready {
            if !allSamples.isEmpty {
                pendingTranscription = (samples: allSamples, prefixRaw: [])
            } else {
                overlay.hide()
                finishSession()
            }
        } else if !allSamples.isEmpty {
            let gen = sessionGeneration
            Task { @MainActor [weak self] in
                await runningSegmentTask?.value
                guard let self, self.sessionGeneration == gen else { return }

                let offset = min(self.segmentedSampleOffset, allSamples.count)
                let tailSamples = Array(allSamples.dropFirst(offset))
                let tailRaw = tailSamples.isEmpty ? "" : await self.transcribeSamplesAsync(tailSamples)
                guard self.sessionGeneration == gen else { return }

                let combinedRaw = Segmenter.join(self.completedSegments.map(\.raw) + [tailRaw])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if combinedRaw.isEmpty {
                    self.overlay.hide()
                    self.finishSession()
                } else {
                    self.polishAndDeliver(raw: combinedRaw, generation: gen)
                }
            }
        } else {
            overlay.hide()
            finishSession()
        }
    }

    private func polishAndDeliver(raw: String, generation gen: Int) {
        let rawNormalized = formatBase(raw)
        let vocab = activeVocabulary
        if config.polishEnabled && polisher.state == .ready {
            let lang = config.language.isEmpty ? nil : config.language
            if PolishGate.passages(raw).contains(where: \.needsPolish) {
                overlay.showProcessing(stage: "Polishing…")
            }
            polisher.polish(raw, language: lang, vocabulary: vocab) { [weak self] polished in
                guard let self, self.sessionGeneration == gen else { return }
                let finalText = self.formatOutput(polished)
                self.deliverFinal(finalText: finalText, rawText: rawNormalized, generation: gen)
            }
        } else {
            let finalText = formatOutput(TextNormalizer.stripFillers(raw))
            deliverFinal(finalText: finalText, rawText: rawNormalized, generation: gen)
        }
    }

    private func deliverFinal(finalText: String, rawText: String, generation gen: Int) {
        guard !finalText.isEmpty else {
            overlay.hide()
            finishSession()
            return
        }
        let entry = config.remember(text: finalText, raw: rawText)
        let vocabForSession = activeVocabulary
        if config.collectTrainingSamples, let entry, !sessionSamplesForStorage.isEmpty {
            SampleStore.saveSample(
                id: entry.id,
                samples: sessionSamplesForStorage,
                raw: rawText,
                text: finalText,
                language: config.language,
                vocabulary: vocabForSession
            )
        }
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
        let output = wrapInVoiceTag(finalText, raw: rawText)
        let delivery = focusTracker.resolveDelivery()
        let target = focusTracker.target
        let shouldAutoLearn = config.autoLearnEnabled && !config.voiceTagEnabled

        isDelivering = true
        syncHotkeyState()
        PasteService.deliver(
            output,
            delivery: delivery,
            copyToClipboard: config.copyToClipboard,
            focusTarget: target
        ) { [weak self] outcome in
            guard let self, self.sessionGeneration == gen else { return }
            switch outcome {
            case .inserted:
                self.overlay.showDone(finalText)
                if shouldAutoLearn {
                    self.editObserver.observe(
                        inserted: output,
                        raw: rawText,
                        historyID: entry?.id,
                        target: target,
                        knownCorrections: self.config.corrections,
                        vocabulary: vocabForSession
                    ) { [weak self] suggestion in
                        self?.handleAutoLearnSuggestion(suggestion)
                    }
                }
            case .copied:
                self.overlay.showCopied(finalText)
            }
            self.finishSession()
        }
    }

    private func handleAutoLearnSuggestion(_ suggestion: EditObserver.Suggestion) {
        guard !recorder.isRecording, !isProcessing else { return }
        pendingLearnSuggestion = suggestion
        statusBar.rebuildMenu()
        let summary = suggestion.lessons
            .map { "\"\($0.heard)\" → \"\($0.meant)\"" }
            .joined(separator: "  ·  ")
        overlay.showLearnPrompt(
            summary: summary,
            duration: 8.5,
            onRemember: { [weak self] in
                self?.acceptPendingLearnSuggestion()
            },
            onDismiss: { [weak self] in
                self?.pendingLearnSuggestion = nil
                self?.statusBar.rebuildMenu()
            }
        )
    }

    func acceptPendingLearnSuggestion() {
        guard let suggestion = pendingLearnSuggestion else { return }
        pendingLearnSuggestion = nil
        rememberCorrections(suggestion.lessons)
        if let id = suggestion.historyID {
            config.updateHistory(id: id, text: suggestion.editedText)
            if config.collectTrainingSamples {
                SampleStore.markVerified(id: id, correctedText: suggestion.editedText)
            }
        }
        SoundFeedback.play(.learned, enabled: config.soundFeedbackEnabled)
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
        overlay.showNotice("Learned \(suggestion.lessons.count) correction\(suggestion.lessons.count > 1 ? "s" : "")", duration: 1.6)
    }

    private func finishSession() {
        let startNext = isNextWaiting
        isNextWaiting = false
        isProcessing = false
        isStoppingRecording = false
        isDelivering = false
        isStreaming = false
        completedSegments = []
        segmentedSampleOffset = 0
        sessionSamplesForStorage = []
        polisher.forgetSession()
        resetTypingState()
        syncHotkeyState()
        resetIdleTimer()

        if startNext {
            DispatchQueue.main.async { [weak self] in
                self?.startRecording(startupTrace: RecordingStartupTrace())
            }
        }
    }

    private func formatBase(_ text: String) -> String {
        let normalized = TextNormalizer.normalize(text, spacing: config.cjkLatinSpacing)
        return config.omitFinalStop ? TextNormalizer.withoutFinalStop(normalized) : normalized
    }

    private func formatOutput(_ text: String) -> String {
        var result = TextNormalizer.normalize(text, spacing: config.cjkLatinSpacing)
        result = VocabularyMatcher.apply(activeVocabulary, to: result, spacing: config.cjkLatinSpacing)
        result = Corrections.apply(config.corrections, to: result, spacing: config.cjkLatinSpacing)
        if config.omitFinalStop {
            result = TextNormalizer.withoutFinalStop(result)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func syncHotkeyState() {
        hotkey.setState(isRecording: recorder.isRecording || isNextWaiting, isCancellable: isCancellable)
    }

    private func resetTypingState(clearFocus: Bool = true) {
        sessionGeneration += 1
        displayedText = ""
        confirmedRaw = ""
        if clearFocus {
            sessionContextTerms = []
            focusTracker.clear()
            overlay.setAnchor(nil)
        }
    }

    // MARK: - Audio level feed

    private func startLevelFeed(startupTrace trace: RecordingStartupTrace) {
        stopLevelFeed()
        var receivedFirstTick = false
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.overlay.audioLevel = self.recorder.level
            if !receivedFirstTick {
                receivedFirstTick = true
                trace.mark("First audio-level UI tick")
            }
        }
    }

    private func stopLevelFeed() {
        levelTimer?.invalidate()
        levelTimer = nil
        overlay.audioLevel = 0
    }

    // MARK: - Model

    func openSettings(tab: SettingsTab = .general) {
        settingsWindowController?.show(tab: tab)
    }

    func selectModel(_ modelID: String) {
        guard modelID != config.model else { return }
        config.model = modelID
        if let family = AppConfig.modelFamilies.first(where: { $0.hasVariant(modelID) }),
           let variant = family.variant(of: modelID) {
            config.modelVariants[family.name] = variant
        }
        config.save()
        asr.reload(
            model: modelID,
            customModelDirectory: config.effectiveCustomASRDirectory,
            useHFMirror: config.useHFMirror
        )
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func setCustomASRModelPath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != config.customASRModelPath else { return }
        config.customASRModelPath = trimmed
        config.save()
        asr.reload(
            model: config.model,
            customModelDirectory: config.effectiveCustomASRDirectory,
            useHFMirror: config.useHFMirror
        )
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func setUseHFMirror(_ enabled: Bool) {
        guard config.useHFMirror != enabled else { return }
        config.useHFMirror = enabled
        config.save()
        settingsWindowController?.refreshIfVisible()
    }

    func setCollectTrainingSamples(_ enabled: Bool) {
        guard config.collectTrainingSamples != enabled else { return }
        config.collectTrainingSamples = enabled
        config.save()
        settingsWindowController?.refreshIfVisible()
    }

    // MARK: - Polish

    func togglePolish() {
        config.polishEnabled.toggle()
        config.save()
        if config.polishEnabled && polisher.state == .idle {
            polisher.loadModel(config.polishModel, useHFMirror: config.useHFMirror)
        } else if !config.polishEnabled {
            polisher.unload(clearPrefixes: true)
        }
        statusBar.rebuildMenu()
        updateStatusText()
        settingsWindowController?.refreshIfVisible()
    }

    func selectPolishModel(_ modelID: String) {
        guard modelID != config.polishModel else { return }
        config.polishModel = modelID
        config.save()
        if config.polishEnabled {
            polisher.unload(clearPrefixes: true)
            polisher.loadModel(modelID, useHFMirror: config.useHFMirror)
        }
        statusBar.rebuildMenu()
        updateStatusText()
        settingsWindowController?.refreshIfVisible()
    }

    private func updateStatusText() {
        guard asr.state == .ready else { return }
        let polishTag: String
        if config.polishEnabled {
            polishTag = polisher.state == .ready ? " + polish" : " (polish loading...)"
        } else {
            polishTag = ""
        }
        statusBar.setStatus("Ready — \(config.modelLabel)\(polishTag)")
        statusBar.setLoading(false)
    }

    // MARK: - Hotkey

    private func bindHotkey() {
        let tapMode = config.tapMode
        let onAction: (TapDetector.Action) -> Void = { [weak self] action in
            let trace = action == .start
                ? RecordingStartupTrace(eventTimestamp: self?.hotkey.pressedEventTimestamp)
                : nil
            trace?.mark("Hotkey delivered")
            DispatchQueue.main.async {
                guard let self else { return }
                switch action {
                case .start:
                    self.startRecording(startupTrace: trace ?? RecordingStartupTrace())
                case .finish:
                    self.stopAndTranscribe()
                case .takeBack:
                    self.takeBackRecording()
                case .cancel:
                    self.cancelCurrentDictation()
                }
            }
        }

        if config.hotkeyIsMediaKey {
            hotkey.registerMediaKey(
                nxKeyType: config.hotkeyKeyCode,
                mode: tapMode,
                onAction: onAction
            )
        } else {
            hotkey.register(
                keyCode: UInt32(config.hotkeyKeyCode),
                modifiers: UInt32(config.hotkeyModifiers),
                mode: tapMode,
                onAction: onAction
            )
        }
        syncHotkeyState()
    }

    // MARK: - Language

    func selectLanguage(_ lang: String) {
        guard lang != config.language else { return }
        config.language = lang
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    // MARK: - Streaming

    func toggleStreaming() {
        config.streamingEnabled.toggle()
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    // MARK: - Hotkey mode & Audio/UX preferences

    func updateHotkey(keyCode: Int, modifiers: Int, isMediaKey: Bool) {
        config.hotkeyKeyCode = keyCode
        config.hotkeyModifiers = modifiers
        config.hotkeyIsMediaKey = isMediaKey
        config.save()
        hotkey.unregister()
        bindHotkey()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func selectMicrophone(_ uid: String) {
        guard config.preferredInputDeviceUID != uid else { return }
        config.preferredInputDeviceUID = uid
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func setIdleOffloadMinutes(_ minutes: Int) {
        guard config.idleOffloadMinutes != minutes else { return }
        config.idleOffloadMinutes = minutes
        config.save()
        resetIdleTimer()
        settingsWindowController?.refreshIfVisible()
    }

    func setSoundFeedback(_ enabled: Bool) {
        guard config.soundFeedbackEnabled != enabled else { return }
        config.soundFeedbackEnabled = enabled
        config.save()
        settingsWindowController?.refreshIfVisible()
    }

    func setContextBiasing(_ enabled: Bool) {
        guard config.contextBiasingEnabled != enabled else { return }
        config.contextBiasingEnabled = enabled
        config.save()
        settingsWindowController?.refreshIfVisible()
    }

    func setAutoLearn(_ enabled: Bool) {
        guard config.autoLearnEnabled != enabled else { return }
        config.autoLearnEnabled = enabled
        config.save()
        if !enabled {
            editObserver.cancel()
            pendingLearnSuggestion = nil
            statusBar.rebuildMenu()
        }
        settingsWindowController?.refreshIfVisible()
    }

    func setCopyToClipboard(_ enabled: Bool) {
        guard config.copyToClipboard != enabled else { return }
        config.copyToClipboard = enabled
        config.save()
        settingsWindowController?.refreshIfVisible()
    }

    func selectHotkeyMode(_ mode: String) {
        guard config.hotkeyMode != mode else { return }
        config.hotkeyMode = mode
        config.save()
        hotkey.unregister()
        bindHotkey()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func toggleHotkeyMode() {
        let next: String
        switch config.hotkeyMode {
        case "smart": next = "toggle"
        case "toggle": next = "hold"
        default: next = "smart"
        }
        selectHotkeyMode(next)
    }

    // MARK: - Formatting, Vocabulary, Corrections & History

    func toggleCJKSpacing() {
        config.cjkLatinSpacing.toggle()
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func toggleOmitFinalStop() {
        config.omitFinalStop.toggle()
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func toggleVoiceTag() {
        config.voiceTagEnabled.toggle()
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func copyHistoryEntry(_ entry: HistoryEntry) {
        PasteService.copyLocal(entry.text)
        overlay.showNotice("Copied to clipboard", duration: 1.5)
    }

    func saveEditedHistoryEntry(_ entry: HistoryEntry, editedText: String) -> [Correction] {
        let edited = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty else { return [] }
        config.updateHistory(id: entry.id, text: edited)
        if config.collectTrainingSamples {
            SampleStore.markVerified(id: entry.id, correctedText: edited)
        }
        PasteService.copyLocal(edited)
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()

        return Corrections.learnable(
            from: entry.text,
            to: edited,
            raw: entry.raw,
            known: config.corrections,
            vocabulary: config.vocabulary
        )
    }

    func addVocabularyWords(_ words: [String]) {
        for word in words {
            config.addVocabulary(word)
        }
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func rememberCorrections(_ lessons: [Correction]) {
        for lesson in lessons {
            config.addCorrection(lesson)
            let meant = lesson.meant.trimmingCharacters(in: .whitespacesAndNewlines)
            if meant.count >= 3 && meant.contains(where: { $0.isASCII && $0.isLetter }) {
                config.addVocabulary(meant)
            }
        }
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func correctHistoryEntry(_ entry: HistoryEntry) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Correct Dictation"
        alert.informativeText = "Edit misheard words below. Parrot can learn the correction for future dictations."
        alert.alertStyle = .informational
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = entry.text
        alert.accessoryView = field
        alert.addButton(withTitle: "Save & Copy")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let edited = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !edited.isEmpty else { return }

        if let idx = config.history.firstIndex(where: { $0.id == entry.id }) {
            config.history[idx].text = edited
            config.save()
        }
        PasteService.copyLocal(edited)
        statusBar.rebuildMenu()

        let lessons = Corrections.learnable(
            from: entry.text,
            to: edited,
            raw: entry.raw,
            known: config.corrections,
            vocabulary: config.vocabulary
        )
        guard !lessons.isEmpty else { return }

        let summary = lessons.map { "\"\($0.heard)\" → \"\($0.meant)\"" }.joined(separator: "\n")
        let confirm = NSAlert()
        confirm.messageText = "Remember Correction\(lessons.count > 1 ? "s" : "")?"
        confirm.informativeText = "Apply automatically from now on:\n\(summary)"
        confirm.alertStyle = .informational
        confirm.addButton(withTitle: "Remember")
        confirm.addButton(withTitle: "Just This Once")
        if confirm.runModal() == .alertFirstButtonReturn {
            rememberCorrections(lessons)
        }
    }

    func clearHistory() {
        config.history.removeAll()
        config.save()
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func promptAddVocabulary() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Add Vocabulary"
        alert.informativeText = "Enter names or technical terms (comma-separated for multiple) to bias Qwen3-ASR recognition:"
        alert.alertStyle = .informational
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "e.g. Claude Code, MLX, Sunra"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for token in field.stringValue.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" }) {
            config.addVocabulary(String(token))
        }
        statusBar.rebuildMenu()
    }

    func removeVocabulary(_ word: String) {
        config.removeVocabulary(word)
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    func promptAddCorrection() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Add Correction Rule"
        alert.informativeText = "Automatically replace a misheard word or phrase:"
        alert.alertStyle = .informational

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 58))
        let heardField = NSTextField(frame: NSRect(x: 0, y: 32, width: 320, height: 24))
        heardField.placeholderString = "Misheard (e.g. Cloud Code)"
        let meantField = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        meantField.placeholderString = "Meant (e.g. Claude Code)"
        container.addSubview(heardField)
        container.addSubview(meantField)
        alert.accessoryView = container
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = heardField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let heard = heardField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let meant = meantField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !heard.isEmpty, !meant.isEmpty else { return }
        config.addCorrection(Correction(heard: heard, meant: meant))
        statusBar.rebuildMenu()
    }

    func removeCorrection(_ rule: Correction) {
        config.removeCorrection(rule)
        statusBar.rebuildMenu()
        settingsWindowController?.refreshIfVisible()
    }

    private func wrapInVoiceTag(_ text: String, raw: String? = nil) -> String {
        guard config.voiceTagEnabled else { return text }
        if let raw, raw != text {
            let escaped = raw
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "<voice raw=\"\(escaped)\">\(text)</voice>"
        }
        return "<voice>\(text)</voice>"
    }

    // MARK: - Accessors

    var currentConfig: AppConfig { config }
}
