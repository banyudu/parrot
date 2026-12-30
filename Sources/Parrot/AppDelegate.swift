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
    private var statusBar: StatusBarController!

    private let focusTracker = FocusTracker()
    private var levelTimer: Timer?
    private var isStreaming = false
    private var canLiveType = false
    private var isProcessing = false
    private var isStoppingRecording = false
    private var isDelivering = false
    private var isNextWaiting = false
    private var maxDurationTimer: Timer?

    private var displayedText = ""
    private var confirmedRaw = ""
    private var polishedPrefix = ""
    private var lastPolishBoundary = 0
    private var isPolishing = false
    private var sessionGeneration = 0

    // Long-recording segmentation (for non-streaming batch mode)
    private var segmentTask: Task<Void, Never>?
    private var segmentedSampleOffset = 0
    private var completedSegments: [(raw: String, polished: String)] = []

    // Unfinished recovery (retained in memory for 5 minutes after Esc cancel or error)
    private(set) var unfinished: UnfinishedDictation?
    private var unfinishedTimer: Timer?
    private let unfinishedRetentionSeconds: TimeInterval = 5 * 60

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
        statusBar = StatusBarController(delegate: self)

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
            case .downloading(let pct):
                self.statusBar.setStatus("Downloading ASR... \(Int(pct))%")
                self.statusBar.setLoading(true)
            case .loading:
                self.statusBar.setStatus("Loading ASR model...")
                self.statusBar.setLoading(true)
            case .ready:
                self.updateStatusText()
                if self.pendingRecordingStart && self.recorder.isRecording {
                    self.pendingRecordingStart = false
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
                    self.overlay.showError()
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
        }

        PasteService.ensureAccessibility()
        bindHotkey()
        AutoUpdater.shared.isGoodMomentToRestart = { [weak self] in
            self?.isSettled ?? true
        }
        AutoUpdater.shared.checkOnLaunch()

        asr.start(model: config.model, useHFMirror: config.useHFMirror)
        if config.polishEnabled {
            polisher.loadModel(config.polishModel, useHFMirror: config.useHFMirror)
        }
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
        overlay.showProcessing()
        let lang = config.language.isEmpty ? nil : config.language
        let gen = sessionGeneration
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
        asr.transcribe(samples: samples, language: lang, vocabulary: config.vocabulary) { [weak self] result in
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
                self.overlay.showError()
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
        cancelIdleTimer()
        polisher.forgetSession()
        segmentedSampleOffset = 0
        completedSegments = []
        segmentTask?.cancel()
        segmentTask = nil
        isStoppingRecording = false
        isDelivering = false

        focusTracker.capture()
        FocusTracker.prepare()
        trace.mark("Focus captured")
        canLiveType = (focusTracker.delivery == .insert && !config.copyToClipboard)
        overlay.setAnchor(focusTracker.cursorRect())
        trace.mark("Cursor anchor resolved")

        let modelReady = asr.state == .ready

        if !modelReady {
            switch asr.state {
            case .idle, .error:
                asr.start(model: config.model, useHFMirror: config.useHFMirror)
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

            try recorder.start(startupTrace: trace)
            trace.mark("Microphone startup complete")
            overlay.showRecording(startupTrace: trace)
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
            overlay.showError()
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
        let vocab = config.vocabulary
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
        return await withCheckedContinuation { cont in
            polisher.polish(text, language: lang) { polished in
                cont.resume(returning: polished)
            }
        }
    }

    // MARK: - Streaming text

    private func handleStreamUpdate(confirmed: String, provisional: String) {
        confirmedRaw = confirmed
        let desired = buildDisplayText(provisional: provisional)
        if desired != displayedText {
            if canLiveType {
                if PasteService.replaceText(from: displayedText, to: desired, focusTarget: focusTracker.target) {
                    displayedText = desired
                }
            } else {
                displayedText = desired
                overlay.updateText(desired, provisional: "")
            }
        }
        trySentencePolish()
    }

    private func buildDisplayText(provisional: String) -> String {
        let unpolished = String(confirmedRaw.dropFirst(lastPolishBoundary))
        return polishedPrefix + unpolished + provisional
    }

    private static let sentenceEnders: CharacterSet = {
        var cs = CharacterSet()
        for s in [".", "!", "?", "。", "！", "？", "\n"] {
            cs.insert(s.unicodeScalars.first!)
        }
        return cs
    }()

    private func trySentencePolish() {
        guard config.polishEnabled, polisher.state == .ready, !isPolishing else { return }

        let unpolished = String(confirmedRaw.dropFirst(lastPolishBoundary))
        guard let lastEnd = unpolished.rangeOfCharacter(from: Self.sentenceEnders, options: .backwards) else { return }
        let sentenceEnd = unpolished.distance(from: unpolished.startIndex, to: lastEnd.upperBound)
        guard sentenceEnd > 0 else { return }

        let toPolish = String(unpolished.prefix(sentenceEnd))
        let boundary = lastPolishBoundary + sentenceEnd
        isPolishing = true
        let gen = sessionGeneration

        let lang = config.language.isEmpty ? nil : config.language
        polisher.polish(toPolish, language: lang) { [weak self] polished in
            guard let self else { return }
            self.isPolishing = false
            guard self.sessionGeneration == gen else { return }

            let oldDisplay = self.displayedText
            let nextPolishedPrefix = self.polishedPrefix + polished
            let remaining = String(self.confirmedRaw.dropFirst(boundary))
            let newDisplay = nextPolishedPrefix + remaining
            if newDisplay != oldDisplay {
                if self.canLiveType {
                    if PasteService.replaceText(from: oldDisplay, to: newDisplay, focusTarget: self.focusTracker.target) {
                        self.polishedPrefix = nextPolishedPrefix
                        self.lastPolishBoundary = boundary
                        self.displayedText = newDisplay
                    } else {
                        return
                    }
                } else {
                    self.polishedPrefix = nextPolishedPrefix
                    self.lastPolishBoundary = boundary
                    self.displayedText = newDisplay
                    self.overlay.updateText(newDisplay, provisional: "")
                }
            } else {
                self.polishedPrefix = nextPolishedPrefix
                self.lastPolishBoundary = boundary
            }

            self.trySentencePolish()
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

        if canLiveType && !displayedText.isEmpty {
            PasteService.deleteBackward(count: displayedText.count, focusTarget: focusTracker.target)
        }

        isProcessing = false
        isStoppingRecording = false
        isDelivering = false
        isStreaming = false
        canLiveType = false
        completedSegments = []
        segmentedSampleOffset = 0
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
        canLiveType = false
        overlay.setAnchor(focusTracker.cursorRect())
        isProcessing = true
        syncHotkeyState()
        overlay.showProcessing()

        sessionGeneration += 1
        let gen = sessionGeneration

        if asr.state != .ready {
            if case .idle = asr.state {
                asr.start(model: config.model, useHFMirror: config.useHFMirror)
            } else if case .error = asr.state {
                asr.start(model: config.model, useHFMirror: config.useHFMirror)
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
        overlay.showProcessing()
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
            asr.transcribe(samples: allSamples, language: lang, vocabulary: config.vocabulary) { [weak self] result in
                guard let self, self.sessionGeneration == gen else { return }
                switch result {
                case .success(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.confirmedRaw = trimmed
                    self.finishWithText(trimmed)
                case .failure:
                    self.keepUnfinished(samples: allSamples, completedRaw: [], completedPolished: [], preview: self.displayedText)
                    if self.canLiveType && !self.displayedText.isEmpty {
                        PasteService.deleteBackward(count: self.displayedText.count, focusTarget: self.focusTracker.target)
                    }
                    self.finishSession()
                    self.overlay.showError()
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
        if config.polishEnabled && polisher.state == .ready {
            let lang = config.language.isEmpty ? nil : config.language
            polisher.polish(raw, language: lang) { [weak self] polished in
                guard let self, self.sessionGeneration == gen else { return }
                let finalText = self.formatOutput(polished)
                self.deliverFinal(finalText: finalText, rawText: rawNormalized, generation: gen)
            }
        } else {
            let finalText = formatOutput(TextNormalizer.stripFillers(raw))
            deliverFinal(finalText: finalText, rawText: rawNormalized, generation: gen)
        }
    }

    private func finishWithText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            if canLiveType && !displayedText.isEmpty {
                PasteService.deleteBackward(count: displayedText.count, focusTarget: focusTracker.target)
            }
            finishSession()
            overlay.hide()
            return
        }

        let gen = sessionGeneration

        let lang = config.language.isEmpty ? nil : config.language
        let rawNormalized = formatBase(trimmed)

        if !canLiveType || displayedText.isEmpty {
            polishAndDeliver(raw: trimmed, generation: gen)
            return
        }

        if config.polishEnabled && polisher.state == .ready {
            let interim = formatOutput(trimmed)
            if PasteService.replaceText(from: displayedText, to: interim, focusTarget: focusTracker.target) {
                displayedText = interim
            }
            polisher.polish(trimmed, language: lang) { [weak self] polished in
                guard let self, self.sessionGeneration == gen else { return }
                let finalText = self.formatOutput(polished)
                let output = self.wrapInVoiceTag(finalText, raw: rawNormalized)
                self.config.remember(text: finalText, raw: rawNormalized)
                self.statusBar.rebuildMenu()
                self.isDelivering = true
                self.syncHotkeyState()
                if PasteService.replaceText(from: self.displayedText, to: output, focusTarget: self.focusTracker.target) {
                    self.displayedText = output
                    self.overlay.showDone()
                } else {
                    PasteService.copyLocal(output)
                    self.overlay.showCopied(finalText)
                }
                self.finishSession()
            }
        } else {
            let finalText = formatOutput(TextNormalizer.stripFillers(trimmed))
            let output = wrapInVoiceTag(finalText, raw: rawNormalized)
            config.remember(text: finalText, raw: rawNormalized)
            statusBar.rebuildMenu()
            isDelivering = true
            syncHotkeyState()
            if PasteService.replaceText(from: displayedText, to: output, focusTarget: focusTracker.target) {
                displayedText = output
                overlay.showDone()
            } else {
                PasteService.copyLocal(output)
                overlay.showCopied(finalText)
            }
            finishSession()
        }
    }

    private func deliverFinal(finalText: String, rawText: String, generation gen: Int) {
        guard !finalText.isEmpty else {
            overlay.hide()
            finishSession()
            return
        }
        config.remember(text: finalText, raw: rawText)
        statusBar.rebuildMenu()
        let output = wrapInVoiceTag(finalText, raw: rawText)
        let delivery = focusTracker.resolveDelivery()
        let target = focusTracker.target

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
                self.overlay.showDone()
            case .copied:
                self.overlay.showCopied(finalText)
            }
            self.finishSession()
        }
    }

    private func finishSession() {
        let startNext = isNextWaiting
        isNextWaiting = false
        isProcessing = false
        isStoppingRecording = false
        isDelivering = false
        isStreaming = false
        canLiveType = false
        completedSegments = []
        segmentedSampleOffset = 0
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
        polishedPrefix = ""
        lastPolishBoundary = 0
        isPolishing = false
        if clearFocus {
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

    func selectModel(_ modelID: String) {
        guard modelID != config.model else { return }
        config.model = modelID
        if let family = AppConfig.modelFamilies.first(where: { $0.hasVariant(modelID) }),
           let variant = family.variant(of: modelID) {
            config.modelVariants[family.name] = variant
        }
        config.save()
        asr.reload(model: modelID, useHFMirror: config.useHFMirror)
        statusBar.rebuildMenu()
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
    }

    // MARK: - Streaming

    func toggleStreaming() {
        config.streamingEnabled.toggle()
        config.save()
        statusBar.rebuildMenu()
    }

    // MARK: - Hotkey mode

    func selectHotkeyMode(_ mode: String) {
        guard config.hotkeyMode != mode else { return }
        config.hotkeyMode = mode
        config.save()
        hotkey.unregister()
        bindHotkey()
        statusBar.rebuildMenu()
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
    }

    func toggleOmitFinalStop() {
        config.omitFinalStop.toggle()
        config.save()
        statusBar.rebuildMenu()
    }

    func toggleVoiceTag() {
        config.voiceTagEnabled.toggle()
        config.save()
        statusBar.rebuildMenu()
    }

    func copyHistoryEntry(_ entry: HistoryEntry) {
        PasteService.copyLocal(entry.text)
        overlay.showNotice("Copied to clipboard", duration: 1.5)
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
            for lesson in lessons {
                config.addCorrection(lesson)
            }
            statusBar.rebuildMenu()
        }
    }

    func clearHistory() {
        config.history.removeAll()
        config.save()
        statusBar.rebuildMenu()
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
